# One image recipe for every service: docker build --build-arg SERVICE=payments .
# SERVICE is one of: payments, post-adapter, post-simulator
FROM node:22-alpine AS build
RUN corepack enable
WORKDIR /src
COPY pnpm-lock.yaml pnpm-workspace.yaml package.json .npmrc tsconfig.base.json ./
COPY packages/money/package.json packages/money/
COPY packages/db/package.json packages/db/
COPY packages/fees/package.json packages/fees/
COPY packages/ledger/package.json packages/ledger/
COPY packages/egypt-post/package.json packages/egypt-post/
COPY services/payments/package.json services/payments/
COPY services/post-adapter/package.json services/post-adapter/
COPY services/post-simulator/package.json services/post-simulator/
RUN pnpm install --frozen-lockfile
COPY packages packages
COPY services services
RUN pnpm -r run build
ARG SERVICE
RUN pnpm --filter "@swntq/${SERVICE}" deploy --prod /out

FROM node:22-alpine
ARG SERVICE
ENV NODE_ENV=production
WORKDIR /app
COPY --from=build /out ./
# SQL migrations ship with every image; the payments chart runs them as a pre-upgrade Job
COPY db/migrations ./migrations
USER node
EXPOSE 8080
CMD ["node", "dist/main.js"]
