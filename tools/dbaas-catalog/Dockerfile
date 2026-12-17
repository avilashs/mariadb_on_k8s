# The catalog service: one static Go binary, nothing else.
FROM scratch
COPY dbaas-catalog /dbaas-catalog
USER 65532:65532
ENTRYPOINT ["/dbaas-catalog"]
