# Build context: a complete Linux product, never the source checkout.
# Distroless supplies glibc, the GCC runtime, and certificates without a shell
# or package manager. Existing deployment volumes retain their ownership.
FROM gcr.io/distroless/cc-debian13@sha256:d3060f1f46d2e4b2e11b5dfc1244df4402ec9f3e3cc2ecca5eae6bd1ee76890a
LABEL org.glowcap.rooms.release-check="1" \
      org.opencontainers.image.title="glowcap Rooms" \
      org.opencontainers.image.description="The glowcap Rooms chat directory and web app" \
      org.opencontainers.image.vendor="Glowcap LLC" \
      org.opencontainers.image.url="https://glowcap.org" \
      org.opencontainers.image.source="https://github.com/glowcap-org/glowcap" \
      org.opencontainers.image.licenses="Apache-2.0"
ENV GLOWCAP_ROOMS_PRIVATE_STARTUP=1
COPY . /runtime
WORKDIR /runtime
ENTRYPOINT ["/runtime/bin/glowcap", "apps", "rooms", "serve"]
