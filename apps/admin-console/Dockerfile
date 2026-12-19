# Back-office console: static files served by unprivileged nginx, which also forwards the console's API
# calls to the backend. Run it only on the internal network (VPN / office VLAN), never on the public ingress.
FROM node:22-alpine AS build
WORKDIR /app
COPY package.json package-lock.json ./
RUN npm ci --ignore-scripts
COPY . .
RUN npm run build

FROM nginxinc/nginx-unprivileged:1.29-alpine
COPY nginx.conf.template /etc/nginx/templates/default.conf.template
COPY --from=build /app/dist /usr/share/nginx/html
ENV BACKEND_URL=http://swntq-backend:8080
EXPOSE 8080
