# Call AI Center as a container (used by deploy/vps/docker-compose.yml).
FROM node:22-slim
WORKDIR /app
COPY package.json ./
RUN npm install --include=dev --no-audit --no-fund
COPY . .
RUN npx vite build
ENV NODE_ENV=production PORT=3000 DATA_DIR=/data
EXPOSE 3000
CMD ["npx", "tsx", "server.ts", "--prod"]
