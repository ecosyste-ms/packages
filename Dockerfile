FROM ruby:4.0.10-alpine

ENV APP_ROOT=/usr/src/app
ENV DATABASE_PORT=5432
ENV RUBY_YJIT_ENABLE=1
ENV LD_PRELOAD=/usr/lib/libjemalloc.so.2
WORKDIR $APP_ROOT

# * Setup system
# * Install Ruby dependencies
RUN apk add --update \
    build-base \
    netcat-openbsd \
    git \
    nodejs \
    postgresql-dev \
    tzdata \
    curl \
    curl-dev \
    libc6-compat \
    bash \
    yaml-dev \
    libffi-dev \
    jemalloc \
    brotli \
    libarchive-tools \
    xz \
    zstd \
 && rm -rf /var/cache/apk/*

ARG POM_VERSION=0.1.10
ARG TARGETOS=linux
ARG TARGETARCH=amd64
RUN curl -fsSL "https://github.com/git-pkgs/pom/releases/download/v${POM_VERSION}/pom_${POM_VERSION}_${TARGETOS}_${TARGETARCH}.tar.gz" \
    | tar -xz -C /usr/local/bin pom \
 && pom -version

ARG NEXUS_VERSION=0.1.2
RUN case "$TARGETARCH" in \
      amd64) sha=bfc13aae690f91918cd61bfcdbe2254ae2860844615cc7e87d6a9a80ed4c6f38 ;; \
      arm64) sha=498dccb402c4a23c54828b4e3fbefdc7f35f3315a36a4db457e4d6d2ffeb3990 ;; \
      *) exit 1 ;; \
    esac \
 && curl -fsSL -o /tmp/nexus.tar.gz "https://github.com/git-pkgs/nexus/releases/download/v${NEXUS_VERSION}/nexus_${NEXUS_VERSION}_${TARGETOS}_${TARGETARCH}.tar.gz" \
 && echo "$sha  /tmp/nexus.tar.gz" | sha256sum -c - \
 && tar -xzf /tmp/nexus.tar.gz -C /usr/local/bin nexus \
 && rm /tmp/nexus.tar.gz \
 && nexus sync -h

# Will invalidate cache as soon as the Gemfile changes
COPY Gemfile Gemfile.lock $APP_ROOT/

RUN bundle config --global frozen 1 \
 && bundle config set without 'test' \
 && bundle install --jobs 2

# ========================================================
# Application layer

# Copy application code
COPY . $APP_ROOT

RUN bundle exec bootsnap precompile --gemfile app/ lib/

# Precompile assets for a production environment.
# This is done to include assets in production images on Dockerhub.
RUN RAILS_ENV=production bundle exec rake assets:precompile

RUN adduser -D app \
 && mkdir -p tmp/pids log data public/sitemap \
 && chown -R app tmp log data public/sitemap db/schema.rb \
 && ln -s data/unique-terms.txt unique-terms.txt
USER app

# Startup
CMD ["bin/docker-start"]
