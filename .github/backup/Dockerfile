FROM postgres:18-bookworm@sha256:d010eedf02d9fddccef1645e12d6ea4154b2b412606e130bc2149740613fcbc0

# Only public tools and scripts enter the image. No credentials or backup data in build context.
# Both workflows use ubuntu-24.04 (Linux amd64). Reject other target architectures.
RUN test "$(dpkg --print-architecture)" = amd64
# Official v1.4.0 Linux amd64 release; digest matches the publisher's release asset metadata.
# Requires BuildKit with ADD --checksum support. No apt packages or extra build images.
ADD --checksum=sha256:63d2f666efd5456eff86c956449ecb322f2b6eb6c5a5af4714ebb318650867cd \
    https://github.com/FiloSottile/age/releases/download/v1.4.0/age-v1.4.0-linux-amd64.tar.gz /tmp/age-v1.4.0.tar.gz
RUN tar -xzf /tmp/age-v1.4.0.tar.gz -C /tmp \
    && install -m 755 /tmp/age/age /tmp/age/age-keygen /usr/local/bin/ \
    && test "$(age --version)" = v1.4.0 \
    && test "$(age-keygen --version)" = v1.4.0 \
    && rm -rf -- /tmp/age /tmp/age-v1.4.0.tar.gz
COPY backup.sh production-backup.sh test-backup.sh test-production-tls.sh /usr/local/bin/
RUN chmod 755 /usr/local/bin/backup.sh /usr/local/bin/production-backup.sh \
    /usr/local/bin/test-backup.sh /usr/local/bin/test-production-tls.sh
ENTRYPOINT ["/usr/local/bin/backup.sh"]
