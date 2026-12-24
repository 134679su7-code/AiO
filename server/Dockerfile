FROM rust:slim AS builder
WORKDIR /app
COPY Cargo.toml Cargo.lock ./
RUN mkdir src && echo "fn main(){}" > src/main.rs && cargo build --release && rm -rf src
COPY src ./src
RUN touch src/main.rs && cargo build --release

FROM debian:bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates && rm -rf /var/lib/apt/lists/*
COPY --from=builder /app/target/release/aio-coordinator /usr/local/bin/aio-coordinator
VOLUME ["/data"]
ENV AIO_BIND=0.0.0.0:18443
ENV AIO_DATA_PATH=/data/state.json
ENV AIO_UPDATE_CACHE_DIR=/data/releases
ENV AIO_GITHUB_REPO=""
EXPOSE 18443
ENTRYPOINT ["/usr/local/bin/aio-coordinator"]
