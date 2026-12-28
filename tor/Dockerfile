# cn-torvm — the Tor client. Debian stable's tor (security-patched by Debian,
# no third-party apt key). Rebuilt weekly by scripts/tor-rebuild.sh; out of
# Watchtower because it is a local build.
FROM debian:trixie-slim
# The uid is fixed before the package creates the account, so the state
# volume keeps its owner across rebuilds.
RUN groupadd -g 10002 debian-tor \
 && useradd -u 10002 -g 10002 -d /var/lib/tor -s /usr/sbin/nologin debian-tor \
 && apt-get update \
 && apt-get install -y --no-install-recommends tor iptables netcat-openbsd \
 && rm -rf /var/lib/apt/lists/*
COPY torrc.tmpl entrypoint.sh /etc/torvm/
RUN chmod 0755 /etc/torvm/entrypoint.sh
ARG BUILD_TIME=0
ENV TORVM_BUILD_TIME=${BUILD_TIME}
# Root only for the firewall rules; entrypoint.sh drops to debian-tor.
ENTRYPOINT ["/etc/torvm/entrypoint.sh"]
