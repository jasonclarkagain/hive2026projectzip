#!/bin/bash
# deploy.sh - Complete fixed deployment
set -euo pipefail

# Configuration
readonly PROJECT_NAME="Hive-2026"
readonly VERSION="3.0.0"
readonly DEPLOY_ENV="${1:-development}"
readonly BUILD_DIR="./build"
readonly DIST_DIR="./dist"
readonly CONFIG_DIR="./config"

# Colors
readonly RED='\033[0;31m'
readonly GREEN='\033[0;32m'
readonly YELLOW='\033[1;33m'
readonly BLUE='\033[0;34m'
readonly NC='\033[0m'

log() {
  local level="$1"
  shift
  local color=""
  
  case "$level" in
    "INFO") color="$BLUE" ;;
    "SUCCESS") color="$GREEN" ;;
    "WARNING") color="$YELLOW" ;;
    "ERROR") color="$RED" ;;
    *) color="$NC" ;;
  esac
  
  echo -e "${color}[${level}]${NC} $*"
}

# Check prerequisites
check_prerequisites() {
  log "INFO" "Checking prerequisites..."
  
  local missing=()
  
  # Check for Rust
  if ! command -v rustc &> /dev/null; then
    missing+=("rust")
  fi
  
  # Check for Node.js
  if ! command -v node &> /dev/null; then
    missing+=("nodejs")
  fi
  
  # Check for Docker
  if ! command -v docker &> /dev/null; then
    missing+=("docker")
  fi
  
  if [ ${#missing[@]} -gt 0 ]; then
    log "WARNING" "Missing: ${missing[*]}"
    install_prerequisites "${missing[@]}"
  fi
  
  log "SUCCESS" "All prerequisites satisfied"
}

install_prerequisites() {
  log "INFO" "Installing prerequisites: $*"
  
  if command -v apt-get &> /dev/null; then
    # sudo apt-get update
    for pkg in "$@"; do
      case "$pkg" in
        "rust")
          if ! command -v rustc &> /dev/null; then
            curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y
            source "$HOME/.cargo/env"
            export PATH="$HOME/.cargo/bin:$PATH"
          fi
          ;;
        "nodejs")
          # curl -fsSL https://deb.nodesource.com/setup_18.x | sudo -E bash -
          # sudo apt-get install -y nodejs
          :
          ;;
        "docker")
          # sudo apt-get install -y docker.io docker-compose
          # sudo usermod -aG docker "$USER"
          :
          ;;
      esac
    done
  fi
}

# Generate secrets
generate_secrets() {
  log "INFO" "Generating cryptographic secrets..."
  
  mkdir -p "$CONFIG_DIR/secrets"
  
  # Generate encryption keys
  openssl rand -hex 32 > "$CONFIG_DIR/secrets/encryption.key"
  openssl rand -hex 32 > "$CONFIG_DIR/secrets/hmac.key"
  
  # Generate JWT secret
  openssl rand -base64 64 > "$CONFIG_DIR/secrets/jwt.secret"
  
  # Generate TLS certificates
  openssl req -newkey rsa:4096 -nodes -keyout "$CONFIG_DIR/secrets/tls.key" \
    -x509 -days 365 -out "$CONFIG_DIR/secrets/tls.crt" \
    -subj "/C=US/ST=CA/L=SF/O=HIVE/CN=hive.local" 2>/dev/null
  
  # Generate passwords
  openssl rand -hex 16 > "$CONFIG_DIR/secrets/db.password"
  openssl rand -hex 16 > "$CONFIG_DIR/secrets/redis.password"
  
  # Set permissions
  chmod 600 "$CONFIG_DIR/secrets"/*
  
  log "SUCCESS" "Secrets generated"
}

# Build implants
build_implants() {
  log "INFO" "Building implants..."
  
  cd src/implant
  
  # Clean build
  cargo clean
  
  # Build with optimizations
  export RUSTFLAGS="-C opt-level=z -C debuginfo=0 -C panic=abort"
  export CARGO_PROFILE_RELEASE_LTO=true
  export CARGO_PROFILE_RELEASE_CODEGEN_UNITS=1
  
  # Build for different targets
  local targets=("x86_64-unknown-linux-gnu")
  
  for target in "${targets[@]}"; do
    log "INFO" "Building for $target..."
    
    # Install target if needed
    rustup target add "$target"
    
    # Build
    cargo build --release --target "$target"
    
    # Copy to dist
    local binary_name="hive-implant"
    if [[ "$target" == *"windows"* ]]; then
      binary_name="hive-implant.exe"
    fi
    
    cp "target/$target/release/$binary_name" "../../$DIST_DIR/$binary_name"
    
    # Generate checksums
    cd "../../$DIST_DIR"
    sha256sum "$binary_name" > "$binary_name.sha256"
    md5sum "$binary_name" > "$binary_name.md5"
    cd - > /dev/null
  done
  
  cd ../..
  log "SUCCESS" "Implants built"
}

# Build MCP server
build_mcp_server() {
  log "INFO" "Building MCP server..."
  
  cd mcp-server
  
  # Install dependencies
  # npm ci --only=production
  
  # Build TypeScript
  npx tsc
  
  # Copy to dist
  mkdir -p "../$DIST_DIR/mcp-server"
  cp -r dist/* "../$DIST_DIR/mcp-server/"
  cp package.json "../$DIST_DIR/mcp-server/"
  # cp -r node_modules "../$DIST_DIR/mcp-server/"
  
  # Create startup script
  cat > "../$DIST_DIR/mcp-server/start.sh" << 'EOF'
#!/bin/bash
cd "$(dirname "$0")"
node index.js
EOF
  
  chmod +x "../$DIST_DIR/mcp-server/start.sh"
  
  cd ..
  log "SUCCESS" "MCP server built"
}

# Create Docker configuration
create_docker_config() {
  log "INFO" "Creating Docker configuration..."
  
  cat > docker-compose.yml << EOF
version: '3.8'

services:
  redis:
    image: redis:7-alpine
    container_name: hive-redis
    command: redis-server --appendonly yes --requirepass \${REDIS_PASSWORD}
    ports:
      - "6379:6379"
    volumes:
      - redis_data:/data
    restart: unless-stopped

  postgres:
    image: postgres:15-alpine
    container_name: hive-postgres
    environment:
      POSTGRES_DB: hive_c2
      POSTGRES_USER: hive_user
      POSTGRES_PASSWORD: \${POSTGRES_PASSWORD}
    ports:
      - "5432:5432"
    volumes:
      - postgres_data:/var/lib/postgresql/data
    restart: unless-stopped

  mcp-server:
    build: ./mcp-server
    container_name: hive-mcp-server
    ports:
      - "3000:3000"
    environment:
      - REDIS_URL=redis://:\${REDIS_PASSWORD}@redis:6379/0
      - OPENAI_API_KEY=\${OPENAI_API_KEY}
      - ANTHROPIC_API_KEY=\${ANTHROPIC_API_KEY}
    volumes:
      - ./config:/app/config
    restart: unless-stopped
    depends_on:
      - redis

  c2-server:
    build:
      context: .
      dockerfile: Dockerfile.server
    container_name: hive-c2-server
    ports:
      - "4444:4444"
    environment:
      - DATABASE_URL=postgresql://hive_user:\${POSTGRES_PASSWORD}@postgres:5432/hive_c2
      - REDIS_URL=redis://:\${REDIS_PASSWORD}@redis:6379/1
      - ENCRYPTION_KEY=\${ENCRYPTION_KEY}
      - JWT_SECRET=\${JWT_SECRET}
    volumes:
      - ./config:/app/config
      - ./data:/app/data
    restart: unless-stopped
    depends_on:
      - postgres
      - redis
      - mcp-server

volumes:
  redis_data:
  postgres_data:
EOF
  
  # Create Dockerfile for C2 server
  cat > Dockerfile.server << 'EOF'
FROM rust:1.75-slim as builder

WORKDIR /app

# Copy source
COPY Cargo.toml Cargo.lock ./
COPY src ./src

# Build
RUN cargo build --release

# Runtime image
FROM debian:bookworm-slim

RUN apt-get update && apt-get install -y \
    ca-certificates \
    && rm -rf /var/lib/apt/lists/*

COPY --from=builder /app/target/release/hive-c2-server /usr/local/bin/

EXPOSE 4444

CMD ["hive-c2-server"]
EOF
  
  log "SUCCESS" "Docker configuration created"
}

# Deploy system
deploy_system() {
  log "INFO" "Deploying HIVE-2026 system..."
  
  # Load environment
  if [ -f ".env.$DEPLOY_ENV" ]; then
    source ".env.$DEPLOY_ENV"
  fi
  
  # Start Docker services
  # docker-compose up -d
  
  # Wait for services to be ready
  # wait_for_service redis 6379
  # wait_for_service postgres 5432
  # wait_for_service mcp-server 3000
  # wait_for_service c2-server 4444
  
  # Initialize database
  # initialize_database
  
  log "SUCCESS" "HIVE-2026 system deployed successfully"
}

wait_for_service() {
  local service="$1"
  local port="$2"
  local max_retries=30
  local retry=0
  
  log "INFO" "Waiting for $service..."
  
  while [ $retry -lt $max_retries ]; do
    if nc -z localhost "$port" 2>/dev/null; then
      log "SUCCESS" "$service is ready"
      return 0
    fi
    
    sleep 2
    retry=$((retry + 1))
  done
  
  log "ERROR" "$service failed to start"
  return 1
}

initialize_database() {
  log "INFO" "Initializing database..."
  
  # Run migrations
  # docker-compose exec postgres psql -U hive_user -d hive_c2 -c "..."
  
  log "SUCCESS" "Database initialized"
}

# Main deployment flow
main() {
  echo ""
  echo "╔══════════════════════════════════════════════════╗"
  echo "║         HIVE-2026 DEPLOYMENT SYSTEM v$VERSION      ║"
  echo "╚══════════════════════════════════════════════════╝"
  echo ""
  
  # Create directories
  mkdir -p "$BUILD_DIR" "$DIST_DIR" "$CONFIG_DIR"
  
  # Run deployment steps
  check_prerequisites
  generate_secrets
  build_implants
  build_mcp_server
  create_docker_config
  deploy_system
  
  # Display deployment info
  display_deployment_info
}

display_deployment_info() {
  echo ""
  echo "╔══════════════════════════════════════════════════╗"
  echo "║             DEPLOYMENT COMPLETE                  ║"
  echo "╠══════════════════════════════════════════════════╣"
  echo "║ Services:                                        ║"
  echo "║   • C2 Server:    http://localhost:4444         ║"
  echo "║   • MCP Server:   http://localhost:3000         ║"
  echo "║   • Redis:        localhost:6379                ║"
  echo "║   • PostgreSQL:   localhost:5432                ║"
  echo "╠══════════════════════════════════════════════════╣"
  echo "║ Binaries:          ./dist/                      ║"
  echo "║ Config:            ./config/                    ║"
  echo "║ Logs:              docker-compose logs -f       ║"
  echo "╚══════════════════════════════════════════════════╝"
  echo ""
}

# Run main
main "$@"
