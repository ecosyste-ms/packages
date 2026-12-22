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
