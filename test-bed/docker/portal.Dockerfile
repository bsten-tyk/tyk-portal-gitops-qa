# runtime image for a Portal built by images.sh; the build context is the exported source
FROM debian:trixie-slim
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /opt/portal
COPY --chmod=755 dev-portal /opt/portal/dev-portal
COPY portal.conf default.zip /opt/portal/
COPY app/views /opt/portal/app/views
COPY bootstrap/views /opt/portal/bootstrap/views
COPY public/system /opt/portal/public/system
RUN chown -R 65532:65532 /opt/portal
USER 65532:65532
EXPOSE 3001
ENTRYPOINT ["/opt/portal/dev-portal"]
