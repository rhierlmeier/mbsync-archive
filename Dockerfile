# syntax=docker/dockerfile:1.29@sha256:572cebbc2b15e6f84c077742952674889cb63cd5e9b80abdffcbe587b6f19183

# Mirrors IMAP accounts into Maildir++ folders with mbsync (isync) and can
# push them back for a restore. See archive.sh for the configuration.
FROM alpine:3@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e

# busybox-extras: httpd for the metrics endpoint.
RUN apk add --no-cache \
        bash \
        busybox-extras \
        ca-certificates \
        coreutils \
        findutils \
        isync \
    && mbsync --version \
    && busybox-extras --list | grep -qx httpd

COPY --chmod=0755 archive.sh /usr/local/bin/archive

# Any non-root UID works; the archive directory must be writable for it.
USER 65532:65532
WORKDIR /tmp
CMD ["archive", "loop"]
