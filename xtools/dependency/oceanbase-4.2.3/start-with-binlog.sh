#!/bin/bash
# Start OceanBase (original /root/boot/start.sh of the base image) and then the binlog service:
#   observer(2881) + ob-configserver(8080, deployed by obd) -> oblogproxy binlog mode(2983) -> obproxy(2883)
# MySQL binlog clients (Flink CDC / Canal / Debezium ...) connect to obproxy:
#   host: oceanbase  port: 2883  user: root@<tenant>#<cluster>

cd /root
source /root/boot/env.sh

ENABLE_BINLOG=${ENABLE_BINLOG:-true}
OB_BINLOG_TENANTS=${OB_BINLOG_TENANTS:-${OB_TENANT_NAME}}   # comma separated tenant list
OB_BINLOG_SYS_USER=${OB_BINLOG_SYS_USER:-binlog_sys}
OB_BINLOG_SYS_PASSWORD=${OB_BINLOG_SYS_PASSWORD:-binlog_sys}
OB_BINLOG_MEMORY_LIMIT=${OB_BINLOG_MEMORY_LIMIT:-3G}
OB_MYSQL_PORT=2881
OB_RPC_PORT=2882
OBPROXY_PORT=${OBPROXY_PORT:-2883}
OBPROXY_PROM_PORT=${OBPROXY_PROM_PORT:-2884}
OBLOGPROXY_PORT=2983
CONFIGSERVER_PORT=8080

OBLOGPROXY_HOME=/usr/local/oblogproxy
OBPROXY_HOME=/home/admin/obproxy
BOOT_LOG=/root/boot.log
CONFIG_URL=""

log() { echo "[binlog] $(date '+%F %T') $*"; }

sys_sql() {
  obclient -h127.1 -P${OB_MYSQL_PORT} -uroot@sys ${OB_SYS_PASSWORD:+-p${OB_SYS_PASSWORD}} -A -N -s -e "$1"
}

wait_port() {
  local port=$1 name=$2
  for i in $(seq 1 120); do
    (echo > /dev/tcp/127.0.0.1/${port}) >/dev/null 2>&1 && return 0
    sleep 1
  done
  log "WARN: ${name} port ${port} not ready after 120s"
  return 1
}

port_open() { (echo > /dev/tcp/127.0.0.1/$1) >/dev/null 2>&1; }

# fallback for SLIM mode (fastboot demo cluster has no ob-configserver)
start_own_configserver() {
  local bin home=/root/binlog-configserver
  bin=$(ls /root/obconfigserver/bin/ob-configserver 2>/dev/null || find /root/.obd/repository -type f -name ob-configserver 2>/dev/null | head -1)
  if [ -z "${bin}" ]; then
    log "WARN: ob-configserver binary not found"
    return 1
  fi
  mkdir -p ${home}/log ${home}/run ${home}/data
  cat > ${home}/config.yaml <<EOF
log:
  level: info
  filename: ${home}/log/ob-configserver.log
  maxsize: 30
  maxage: 7
  maxbackups: 10
  localtime: true
  compress: true
server:
  address: "0.0.0.0:${CONFIGSERVER_PORT}"
  run_dir: ${home}/run
vip:
  address: "${OB_SERVER_IP}"
  port: ${CONFIGSERVER_PORT}
storage:
  database_type: sqlite3
  connection_url: "${home}/data/ob-configserver.db?cache=shared&_fk=1"
EOF
  cd ${home} && nohup ${bin} -c ${home}/config.yaml > ${home}/log/stdout.log 2>&1 &
  cd /root
  wait_port ${CONFIGSERVER_PORT} ob-configserver && log "ob-configserver started (${bin})"
}

prepare_config_url() {
  port_open ${CONFIGSERVER_PORT} || start_own_configserver

  # obd sets obconfig_url when ob-configserver is deployed together with observer
  CONFIG_URL=$(sys_sql "SELECT value FROM oceanbase.GV\$OB_PARAMETERS WHERE name='obconfig_url' LIMIT 1")
  if [ -z "${CONFIG_URL}" ]; then
    CONFIG_URL="http://${OB_SERVER_IP}:${CONFIGSERVER_PORT}/services?Action=ObRootServiceInfo&ObCluster=${OB_CLUSTER_NAME}"
    sys_sql "ALTER SYSTEM SET obconfig_url = '${CONFIG_URL}'"
  fi
  log "cluster url: ${CONFIG_URL}"

  # observer pushes rs list to configserver periodically, wait for it, otherwise register manually
  for i in $(seq 1 30); do
    curl -s "${CONFIG_URL}" | grep -q "${OB_RPC_PORT}" && { log "rs list registered"; return 0; }
    sleep 2
  done

  local cluster_id
  cluster_id=$(sys_sql "SELECT value FROM oceanbase.GV\$OB_PARAMETERS WHERE name='cluster_id' LIMIT 1")
  cluster_id=${cluster_id:-1}
  log "register rs list to ob-configserver manually"
  curl -s -X POST -H 'Content-Type: application/json' \
    "http://127.0.0.1:${CONFIGSERVER_PORT}/services?Action=ObRootServiceRegister&ObCluster=${OB_CLUSTER_NAME}&ObClusterId=${cluster_id}&version=2" \
    -d "{\"ObCluster\":\"${OB_CLUSTER_NAME}\",\"ObClusterId\":${cluster_id},\"ObRegion\":\"${OB_CLUSTER_NAME}\",\"ObRegionId\":${cluster_id},\"Type\":\"PRIMARY\",\"RsList\":[{\"address\":\"${OB_SERVER_IP}:${OB_RPC_PORT}\",\"role\":\"LEADER\",\"sql_port\":${OB_MYSQL_PORT}}],\"ReadonlyRsList\":[]}"
  echo
  curl -s "${CONFIG_URL}"; echo
}

create_users() {
  # proxyro: used by obproxy (empty password = obproxy default observer_sys_password)
  sys_sql "CREATE USER IF NOT EXISTS proxyro IDENTIFIED BY ''"
  sys_sql "GRANT SELECT ON *.* TO proxyro"
  # sys tenant user used by oblogproxy / obcdc
  sys_sql "CREATE USER IF NOT EXISTS ${OB_BINLOG_SYS_USER} IDENTIFIED BY '${OB_BINLOG_SYS_PASSWORD}'"
  sys_sql "GRANT ALL PRIVILEGES ON *.* TO ${OB_BINLOG_SYS_USER}"
}

start_oblogproxy() {
  cd ${OBLOGPROXY_HOME}
  local user_x pwd_x
  user_x=$(LD_LIBRARY_PATH=${OBLOGPROXY_HOME}/deps/lib:${LD_LIBRARY_PATH} ./bin/logproxy -x "${OB_BINLOG_SYS_USER}")
  pwd_x=$(LD_LIBRARY_PATH=${OBLOGPROXY_HOME}/deps/lib:${LD_LIBRARY_PATH} ./bin/logproxy -x "${OB_BINLOG_SYS_PASSWORD}")
  [ -f conf/conf.json.orig ] || cp conf/conf.json conf/conf.json.orig
  cp conf/conf.json.orig conf/conf.json
  sed -r -i \
    -e 's/"binlog_mode"[ ]*:[ ]*[a-z]+/"binlog_mode": true/' \
    -e 's/"telemetry_enabled"[ ]*:[ ]*[a-z]+/"telemetry_enabled": false/' \
    -e "s/\"binlog_memory_limit\"[ ]*:[ ]*\"[^\"]*\"/\"binlog_memory_limit\": \"${OB_BINLOG_MEMORY_LIMIT}\"/" \
    -e "s/\"ob_sys_username\"[ ]*:[ ]*\"[^\"]*\"/\"ob_sys_username\": \"${user_x}\"/" \
    -e "s/\"ob_sys_password\"[ ]*:[ ]*\"[^\"]*\"/\"ob_sys_password\": \"${pwd_x}\"/" \
    conf/conf.json
  bash ./run.sh start
  cd /root
  wait_port ${OBLOGPROXY_PORT} oblogproxy && log "oblogproxy (binlog mode) started"
}

start_obproxy() {
  cd ${OBPROXY_HOME}
  pkill -f 'bin/obproxy' >/dev/null 2>&1
  sleep 1
  nohup ./bin/obproxy -p ${OBPROXY_PORT} -l ${OBPROXY_PROM_PORT} \
    -r "${OB_SERVER_IP}:${OB_MYSQL_PORT}" -c ${OB_CLUSTER_NAME} -n obproxy \
    -o "enable_cluster_checkout=false,enable_strict_kernel_release=false,enable_metadb_used=false,skip_proxy_sys_private_check=true,enable_binlog_service=true,binlog_service_ip=127.0.0.1:${OBLOGPROXY_PORT}" \
    > /dev/null 2>&1 &
  cd /root
  wait_port ${OBPROXY_PORT} obproxy || return 1
  log "obproxy started"
  # binlog compatible DDL output (SHOW CREATE TABLE etc.) for tenant sessions via obproxy
  obclient -h127.1 -P${OBPROXY_PORT} -uroot@proxysys -A -e \
    "ALTER proxyconfig SET init_sql='set _show_ddl_in_compat_mode = 1;'" \
    || log "WARN: set obproxy init_sql failed"
}

create_binlogs() {
  local tenant
  for tenant in ${OB_BINLOG_TENANTS//,/ }; do
    log "create binlog for tenant ${OB_CLUSTER_NAME}.${tenant}"
    obclient -h127.1 -P${OBLOGPROXY_PORT} -uroot -A -e \
      "CREATE BINLOG IF NOT EXISTS FOR TENANT \`${OB_CLUSTER_NAME}\`.\`${tenant}\` WITH CLUSTER URL '${CONFIG_URL}'" \
      || log "WARN: create binlog for ${tenant} failed, check ${OBLOGPROXY_HOME}/log"
  done
  obclient -h127.1 -P${OBLOGPROXY_PORT} -uroot -A -e "SHOW BINLOG INSTANCES" 2>/dev/null
}

setup_binlog() {
  log "waiting for oceanbase boot ..."
  while ! grep -q "boot success!" ${BOOT_LOG}; do
    if ! kill -0 ${BOOT_PID} 2>/dev/null; then
      log "oceanbase boot exited, skip binlog service"
      return 1
    fi
    sleep 3
  done
  log "oceanbase boot success, setting up binlog service"
  prepare_config_url
  create_users
  start_oblogproxy
  start_obproxy
  create_binlogs
  log "binlog service ready: mysql -h${OB_SERVER_IP} -P${OBPROXY_PORT} -uroot@${OB_TENANT_NAME}#${OB_CLUSTER_NAME} -e 'show master status'"
}

: > ${BOOT_LOG}
/root/boot/start.sh 2>&1 | tee -a ${BOOT_LOG} &
BOOT_PID=$!

if [ "${ENABLE_BINLOG,,}" == "true" ]; then
  setup_binlog
fi

wait ${BOOT_PID}
