From docker.io/oceanbase/oceanbase-ce:4.2.3.1-101000032024061316

# Binlog service (OBLogProxy binlog mode) compatibility, see oblogproxy v2.0.2_BP1 release notes:
#   OceanBase CE 4.2.3.x (<= v4.2.3_CE_BP1, i.e. 4.2.3.1) + OBProxy CE 4.2.1/4.2.3 + OBLogProxy 2.0.2
ARG OBPROXY_TAG="v4.2.3"
ARG OBPROXY_RPM="obproxy-ce-4.2.3.0-3"
ARG OBLOGPROXY_TAG="v2.0.2_BP1"
ARG OBLOGPROXY_RPM="oblogproxy-2.0.2-101000142024080121"

RUN echo "fs.aio-max-nr=1048576" >> /etc/sysctl.conf && \
    echo -e "* soft nofile 20000\n* hard nofile 20000" >> /etc/security/limits.d/nofile.conf

# base image is Anolis OS 8 -> use el8 packages
# ob-configserver is deployed by obd of the base image (MINI/NORMAL mode, port 8080)
RUN ARCH=$(uname -m) && \
    (id admin >/dev/null 2>&1 || useradd admin) && \
    yum install -y procps-ng curl \
        https://github.com/oceanbase/obproxy/releases/download/${OBPROXY_TAG}/${OBPROXY_RPM}.el8.${ARCH}.rpm \
        https://github.com/oceanbase/oblogproxy/releases/download/${OBLOGPROXY_TAG}/${OBLOGPROXY_RPM}.el8.${ARCH}.rpm && \
    OBPROXY_BIN=$(rpm -ql obproxy-ce | grep -E '/bin/obproxy$' | head -1) && \
    ln -sfn $(dirname $(dirname ${OBPROXY_BIN})) /home/admin/obproxy && \
    test -x /home/admin/obproxy/bin/obproxy && \
    test -x /usr/local/oblogproxy/bin/logproxy && \
    yum clean all

COPY /dependency/oceanbase-4.2.3/start-with-binlog.sh /root/boot/

RUN sed -i 's/\r$//' /root/boot/start-with-binlog.sh && \
    chmod 755 /root/boot/start-with-binlog.sh

# 2881: observer mysql  2882: observer rpc  2883: obproxy (binlog entry)  2983: oblogproxy  8080: ob-configserver
EXPOSE 2881 2882 2883 2983 8080

WORKDIR /root
ENTRYPOINT ["bash", "-c", "/usr/sbin/sshd && /root/boot/start-with-binlog.sh"]
