# The status stub app for the realeyes environment (see status-stub.mjs for
# what it is and why it exists). Built and pushed by the deployer:
#   docker build -t registry.fly.io/sirosid-realeyes-siros-status:<tag> .
#   flyctl auth docker && docker push registry.fly.io/sirosid-realeyes-siros-status:<tag>
FROM node:22-slim
WORKDIR /app
ENV NODE_ENV=production
COPY package.json ./
RUN npm install --omit=dev --no-audit --no-fund
COPY status-stub.mjs ./
USER node
EXPOSE 8080
HEALTHCHECK --interval=30s --timeout=3s CMD node -e "fetch('http://localhost:8080/healthz').then(r=>r.ok?process.exit(0):process.exit(1)).catch(()=>process.exit(1))"
CMD ["node", "status-stub.mjs"]
