FROM node:22-alpine
WORKDIR /app
COPY package.json ./
RUN npm install --omit=dev && rm -rf ~/.npm
COPY server.mjs ./
ENV DEMO_BIND=0.0.0.0:3000
EXPOSE 3000
CMD ["node", "server.mjs"]
