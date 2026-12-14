FROM alpine:3.22
RUN apk add --no-cache curl jq tzdata
COPY watchdog.sh /usr/local/bin/watchdog.sh
COPY targets/ /usr/local/lib/watchdog/targets/
RUN chmod +x /usr/local/bin/watchdog.sh
ENTRYPOINT ["/usr/local/bin/watchdog.sh"]
