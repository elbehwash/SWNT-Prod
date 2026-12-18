# Customer app and merchant app (website / web POS) built for the web inside Docker, served by nginx,
# which also forwards /v1/ to the backend. No Flutter needed on the machine.
FROM ubuntu:24.04 AS build
ARG FLUTTER_VERSION=3.50.3
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends git curl unzip xz-utils ca-certificates >/dev/null && \
    git clone --depth 1 -b ${FLUTTER_VERSION} https://github.com/flutter/flutter.git /opt/flutter
ENV PATH=/opt/flutter/bin:$PATH FLUTTER_SUPPRESS_ANALYTICS=true
RUN flutter config --no-analytics >/dev/null && flutter precache --web
WORKDIR /src
COPY packages ./packages
COPY apps/customer ./apps/customer
COPY apps/merchant ./apps/merchant
# API_BASE_URL is empty on purpose: the apps call /v1/... on the address they were opened from.
RUN cd apps/customer && flutter pub get && \
    flutter build web --release --no-web-resources-cdn --csp --base-href /customer/ --dart-define=API_BASE_URL= && \
    cd ../merchant && flutter pub get && \
    flutter build web --release --no-web-resources-cdn --csp --base-href /merchant/ --dart-define=API_BASE_URL=

FROM nginxinc/nginx-unprivileged:1.29-alpine
COPY deploy/compose/web/nginx.conf /etc/nginx/conf.d/default.conf
COPY deploy/compose/web/index.html deploy/compose/web/start.js deploy/compose/web/start.css deploy/compose/web/logo.png /usr/share/nginx/html/
COPY --from=build /src/apps/customer/build/web /usr/share/nginx/html/customer
COPY --from=build /src/apps/merchant/build/web /usr/share/nginx/html/merchant
USER 101
EXPOSE 8080
