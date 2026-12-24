# A starting point: a static site. Replace it with whatever the app needs --
# any language works, as long as it listens on $PORT (8080 by default).
FROM docker.io/library/busybox:stable
COPY site/ /www/
CMD ["sh", "-c", "exec httpd -f -p ${PORT:-8080} -h /www"]
