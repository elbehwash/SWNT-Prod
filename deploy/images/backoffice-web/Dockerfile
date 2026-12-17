# Back office website (merchant app built for the web). Static files behind an unprivileged nginx.
# Build the site first:  (cd apps/merchant && flutter build web --release --no-web-resources-cdn --csp --dart-define=API_BASE_URL=)
# API_BASE_URL is empty on purpose: the site calls /v1/... on its own origin, which the gateway routes to the API.
# Then, from the repo root:  docker build -f deploy/images/backoffice-web/Dockerfile -t swntq/backoffice-web:<version> .
ARG NGINX_IMAGE=nginxinc/nginx-unprivileged:1.29-alpine
FROM ${NGINX_IMAGE}
COPY deploy/images/backoffice-web/nginx.conf /etc/nginx/conf.d/default.conf
COPY apps/merchant/build/web /usr/share/nginx/html
USER 101
EXPOSE 8080
