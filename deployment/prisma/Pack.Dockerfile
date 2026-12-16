FROM scratch
ARG TARGETARCH
COPY linux_${TARGETARCH}/engines /engines
