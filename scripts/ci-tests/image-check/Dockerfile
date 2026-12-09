# Fixture for .github/workflows/image-check-reusable.yml (validate-infra.yml,
# job image-check-test): a build argument reaches the build, the GH_PAT secret
# does not reach any layer, and check.sh runs read-only with no network.
FROM busybox:1.37.0
ARG CHECK_VALUE
RUN test -n "$CHECK_VALUE" && printf '%s\n' "$CHECK_VALUE" > /check-value
# A secret mount the caller may leave empty (GH_PAT is optional).
RUN --mount=type=secret,id=gh_pat true
COPY check.sh /check.sh
USER 65534:65534
ENTRYPOINT ["/bin/false"]
