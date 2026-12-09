# Fixture for .github/workflows/image-check-reusable.yml (validate-infra.yml,
# job image-check-test): a build argument reaches the build, the GH_PAT secret
# reaches its step and no layer, and check.sh runs read-only with no network.
FROM busybox:1.37.0
ARG CHECK_VALUE
RUN test -n "$CHECK_VALUE" && printf '%s\n' "$CHECK_VALUE" > /check-value
# validate-infra.yml passes the dummy secret value below; the step sees it and
# writes nothing of it.
RUN --mount=type=secret,id=gh_pat test "$(cat /run/secrets/gh_pat)" = "image-check-dummy-secret"
# A directory the test user owns: if the root filesystem were writable, the
# user could write here.
RUN mkdir /owned && chown 65534:65534 /owned
COPY check.sh /check.sh
USER 65534:65534
ENTRYPOINT ["/bin/false"]
