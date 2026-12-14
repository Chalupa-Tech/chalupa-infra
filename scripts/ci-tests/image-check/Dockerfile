# Fixture for .github/workflows/image-check-reusable.yml (validate-infra.yml,
# job image-check-test): a build argument reaches the build, the GH_PAT secret
# reaches its step and no layer, and check.sh runs read-only with no network.
FROM busybox:1.37.0
ARG CHECK_VALUE
RUN test -n "$CHECK_VALUE" && printf '%s\n' "$CHECK_VALUE" > /check-value
# The argument placeholder_commit_arg names arrives as 40 zeros.
ARG CHECK_COMMIT
RUN test "$CHECK_COMMIT" = "0000000000000000000000000000000000000000"
# validate-infra.yml passes a dummy secret; the step sees it (its sha256 below,
# so the value itself is in no RUN line of the build history) and writes nothing
# of it. The workflow's own scan checks no layer holds it.
RUN --mount=type=secret,id=gh_pat test "$(sha256sum < /run/secrets/gh_pat | cut -d' ' -f1)" = \
    "269f40ef6f9013ca256c96c2122fc41d9277cc8eb2423e17ab42089d1d6a5939"
# A directory the test user owns: if the root filesystem were writable, the
# user could write here.
RUN mkdir /owned && chown 65534:65534 /owned
COPY check.sh /check.sh
USER 65534:65534
ENTRYPOINT ["/bin/false"]
