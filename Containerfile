FROM ghcr.io/coreruleset/modsecurity-crs:4.32.0-apache-202612220412@sha256:99e897a125017937227ff8ecbae4310aa63638a5e2bad36aab060cbb1edb2230 AS qos-builder
USER root
ARG MOD_QOS_VERSION=11.79
ARG MOD_QOS_SHA256=314a60638be42203cd0ed6ed1fe22085c082919545561387db4e7cb35594d755
RUN set -x && \
    mkdir -p /output && \
    apt-get update && \
    apt-get install -y --no-install-recommends \
        build-essential libpcre2-dev libssl-dev libapr1-dev libaprutil1-dev ca-certificates && \
    rm -rf /var/lib/apt/lists/* && \
    curl --cacert /etc/ssl/certs/ca-certificates.crt -fsSL \
        -o /output/mod_qos-${MOD_QOS_VERSION}.tar.gz \
        "https://distfiles.macports.org/mod_qos/mod_qos-${MOD_QOS_VERSION}.tar.gz" && \
    echo "${MOD_QOS_SHA256}  /output/mod_qos-${MOD_QOS_VERSION}.tar.gz" | sha256sum -c - && \
    tar -xzf /output/mod_qos-${MOD_QOS_VERSION}.tar.gz -C /output
WORKDIR /output/mod_qos-${MOD_QOS_VERSION}/apache2
RUN /usr/local/apache2/bin/apxs -i -c mod_qos.c -lcrypto -lpcre2-8

FROM ghcr.io/coreruleset/modsecurity-crs:4.32.0-apache-202612220412@sha256:99e897a125017937227ff8ecbae4310aa63638a5e2bad36aab060cbb1edb2230 AS mmdb-builder
USER root
ARG MOD_MAXMINDDB_VERSION=1.3.0
ARG MOD_MAXMINDDB_SHA256=877d3a36fa4bbcf807468c00b8cfedd7e16fa4039c5d465b5490bbdb243ad5cd
RUN set -x && \
    mkdir -p /output && \
    apt-get update && \
    apt-get install -y --no-install-recommends \
        build-essential libmaxminddb-dev libapr1-dev libaprutil1-dev ca-certificates && \
    rm -rf /var/lib/apt/lists/* && \
    curl --cacert /etc/ssl/certs/ca-certificates.crt -fsSL \
        -o /output/mod_maxminddb-${MOD_MAXMINDDB_VERSION}.tar.gz \
        "https://github.com/maxmind/mod_maxminddb/releases/download/${MOD_MAXMINDDB_VERSION}/mod_maxminddb-${MOD_MAXMINDDB_VERSION}.tar.gz" && \
    echo "${MOD_MAXMINDDB_SHA256}  /output/mod_maxminddb-${MOD_MAXMINDDB_VERSION}.tar.gz" | sha256sum -c - && \
    tar -xzf /output/mod_maxminddb-${MOD_MAXMINDDB_VERSION}.tar.gz -C /output
WORKDIR /output/mod_maxminddb-${MOD_MAXMINDDB_VERSION}
RUN ./configure --with-apxs=/usr/local/apache2/bin/apxs && make && \
    cp src/.libs/mod_maxminddb.so /output/mod_maxminddb.so

FROM ghcr.io/coreruleset/modsecurity-crs:4.32.0-apache-202612220412@sha256:99e897a125017937227ff8ecbae4310aa63638a5e2bad36aab060cbb1edb2230

ENV ACCESSLOG=/dev/stdout \
    ERRORLOG='"|/usr/bin/stdbuf -i0 -oL /opt/transform-alert-message.awk"' \
    PERFLOG=/dev/stdout \
    LOGLEVEL=notice \
    TIMEOUT=5 \
    WORKER_CONNECTIONS=250 \
    MODSEC_AUDIT_LOG_PARTS=ABEFHIJZ \
    ANOMALY_INBOUND=1000 \
    ANOMALY_OUTBOUND=1000 \
    ALLOWED_METHODS='GET HEAD POST OPTIONS DELETE PUT PROPFIND' \
    ALLOWED_CONTENT='|application/x-www-form-urlencoded| |multipart/form-data| |text/xml| |application/xml| |application/x-amf| |application/json|' \
    ARG_NAME_LENGTH=256 \
    COMBINED_FILE_SIZES=100000000 \
    MAX_FILE_SIZE=100000000 \
    MAX_NUM_ARGS=300 \
    TOTAL_ARG_LENGTH=100000 \
    MODSEC_PCRE_MATCH_LIMIT=500000 \
    MODSEC_PCRE_MATCH_LIMIT_RECURSION=500000 \
    MODSEC_REQ_BODY_LIMIT=100000000 \
    MODSEC_REQ_BODY_NOFILES_LIMIT=5242880 \
    MODSEC_RESP_BODY_LIMIT=500000000 \
    CLAMD_DEBUG_LOG=off \
    # Use the default docker subnet as the default \
    HEALTHZ_CIDRS=172.18.0.0/24 \
    MOD_QOS_ENABLED=disabled \
    MOD_QOS_LOGENV="" \
    QOS_SRV_MAX_CONN="" \
    QOS_SRV_MAX_CONN_PER_IP="" \
    QOS_SRV_MAX_CONN_CLOSE="" \
    QOS_SRV_MIN_DATA_RATE="" \
    QOS_LOC_REQUEST_LIMIT_DEFAULT="" \
    QOS_CLIENT_EVENT_PER_SEC_LIMIT="" \
    QOS_CLIENT_EVENT_LIMIT_COUNT="60 60" \
    QOS_CLIENT_EVENT_BLOCK_COUNT="" \
    QOS_BLOCK_LOCATION="/" \
    QOS_ALLOW_LOCATION="/healthz" \
    QOS_BLOCK_EVENTS=1 \
    QOS_REQUEST_HEADER_FILTER="" \
    QOS_LIMIT_REQUEST_BODY="" \
    QOS_CLIENT_IP_FROM_HEADER="" \
    QOS_EXCLUDE_IP="" \
    MMDB_FILE="" \
    MMDB_ALLOW="" \
    MMDB_DENY="" \
    MMDB_ALLOW_IP="" \
    MMDB_DENY_IP="" \
    QOS_DEFAULT_CONF_FILE="conf/extra/mod_qos/qos-rules.conf" \
    QOS_CONF_FILE="conf/extra/mod_qos/qos-rules.conf"

USER root

RUN set -x && \
    # Install additional required tools \
	apt-get update && \
	apt-get install -y --no-install-recommends \
		clamdscan \
		coreutils \
		gawk \
		libmaxminddb0 && \
    rm -rf /var/lib/apt/lists/* && \
	apt-get clean && \
    # Restore AWK symlink - our transform-alert-message script assumes GNU awk,\
	# while the default awk implementation of the base image is mawk. \
	ln -sfv /etc/alternatives/awk /usr/bin/awk && \
    # We terminate TLS on the proxy; so remove all SSL config from the vhosts \
    sed -i '/<VirtualHost \*:${SSL_PORT}>/,/<\/VirtualHost>/d' /usr/local/apache2/conf/extra/httpd-vhosts.conf && \
    sed -i '/Include .*httpd-ssl.conf/d' /usr/local/apache2/conf/httpd.conf && \
    sed -i '/^\/usr\/local\/bin\/generate-certificate/d' /docker-entrypoint.sh && \
	sed -i '/# Virtual hosts/i\IncludeOptional /usr/local/apache2/conf/extra/mod_qos/qos-active.conf' /usr/local/apache2/conf/httpd.conf && \
	sed -i '/# Virtual hosts/i\IncludeOptional /usr/local/apache2/conf/extra/geo/geo-active.conf' /usr/local/apache2/conf/httpd.conf && \
	#Make sure the ProxyPass setting for error-pages is included prior to the ones in vhost settings \
	sed -i '/httpd-modsecurity.conf/d' /usr/local/apache2/conf/httpd.conf && \
	sed -i '/# Virtual hosts/i\Include conf/extra/httpd-modsecurity.conf' /usr/local/apache2/conf/httpd.conf && \
    # Disable CRS plugin system \
    sed -i '/activate-plugins/d' /docker-entrypoint.sh && \
    # Disable customized logging configuration - we'll configure this in \
    # ./conf/vshn-logging.conf \
    sed -i '/CustomLog /d' /usr/local/apache2/conf/httpd.conf

# Fix Permissions
# On OpenShift, the container will be started with a random UID and GID 0, so
# we have to make some directories group-writeable.
RUN chgrp -R 0 /opt/owasp-crs && \
    chmod -R g+rwX /opt/owasp-crs
RUN chgrp -R 0 /usr/local/apache2/logs && \
    chmod -R g+rwX /usr/local/apache2/logs
RUN mkdir -p /usr/local/apache2/conf/extra/mod_qos/ && \
    chgrp 0 /usr/local/apache2/conf/extra/mod_qos/ && \
    chmod g+rwX /usr/local/apache2/conf/extra/mod_qos/
RUN mkdir -p /usr/local/apache2/conf/extra/geo/ && \
    chgrp 0 /usr/local/apache2/conf/extra/geo/ && \
    chmod g+rwX /usr/local/apache2/conf/extra/geo/

# Customized configuration files
COPY opt/* /opt/
COPY clamd-config/* /etc/clamav/
COPY apache-config/* /usr/local/apache2/conf/extra/
COPY modsecurity.d/setup.conf /etc/modsecurity.d/setup.conf

COPY --from=qos-builder /usr/local/apache2/modules/mod_qos.so /usr/local/apache2/modules/mod_qos.so
COPY --from=mmdb-builder /output/mod_maxminddb.so /usr/local/apache2/modules/mod_maxminddb.so
COPY httpd-foreground /usr/local/bin/httpd-foreground

# Custom ModSecurity rules
COPY ./custom-rules/before-crs.dist /opt/modsecurity/rules/before-crs.dist
COPY ./custom-rules/after-crs.dist /opt/modsecurity/rules/after-crs.dist

USER 56947:0
