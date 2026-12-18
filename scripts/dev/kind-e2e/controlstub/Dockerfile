# Built by scripts/dev/kind-e2e.sh from a static binary (CGO_ENABLED=0).
FROM scratch
COPY controlstub /controlstub
USER 65534:65534
EXPOSE 9090 8090
ENTRYPOINT ["/controlstub"]
