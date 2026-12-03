# Deploying ByteChat

The whole app (frontend, backend, Redis and an optional HTTPS proxy) runs on
one Linux server with Docker. The database stays on Supabase.

**Put the server and the database in the same region, close to your users.**
For students in India that means Supabase **Mumbai (ap-south-1)** and a server
in Mumbai or Hyderabad. Every API request makes several database round trips,
so a far-away database is the single biggest cause of lag.

## Free setup

| Part | Option |
|---|---|
| Database | Supabase free plan, Mumbai region |
| Server (backend + Redis + frontend) | Oracle Cloud "Always Free" ARM VM (Mumbai/Hyderabad), or GitHub Student Pack credits (DigitalOcean Bangalore, Azure Central India) |
| DNS, HTTPS, DDoS protection | Cloudflare free plan |
| Images | Cloudinary free plan |

Avoid free hosts that sleep when idle (e.g. Render/Koyeb free tiers): every
sleep disconnects all live chats and the first request takes 30-60 s.

## 1. Prepare the server

```bash
# Ubuntu: install Docker
curl -fsSL https://get.docker.com | sh
sudo usermod -aG docker $USER   # log out and back in

git clone https://github.com/rajm012/Byte-Chat.git
cd Byte-Chat
```

Open ports 80 and 443 in the cloud firewall (and in `iptables`/`ufw` on Oracle images).

## 2. Configure

```bash
cp .env.example .env                    # compose settings: Redis password, public URLs, domains
cp backend/.env.example backend/.env    # backend secrets: database, JWT, mail, Cloudinary
```

- In `.env`: set `REDIS_PASSWORD` (`openssl rand -hex 32`) and
  `NEXT_PUBLIC_API_URL=https://api.bytechat.in`.
- In `backend/.env`: set `NODE_ENV=production`,
  `FRONTEND_URL=https://bytechat.in`, the database and Supabase values, and
  fresh JWT secrets (`openssl rand -hex 64`). Redis host/password are
  provided by Docker Compose.

## 3. DNS (Cloudflare)

Create two `A` records pointing to the server's public IP: `bytechat.in` and
`api.bytechat.in` (and `www` if you want it).

- First start with the records **DNS only (grey cloud)** so Caddy can get
  certificates, then switch them to **Proxied (orange cloud)** and set
  SSL/TLS mode to **Full (strict)**. WebSockets work through Cloudflare.
- Once proxied, set `TRUST_CF_CONNECTING_IP=true` in `backend/.env` so rate
  limits see real client IPs, and ideally allow ports 80/443 only from
  [Cloudflare's IP ranges](https://www.cloudflare.com/ips/).

## 4. Start

```bash
docker compose --profile proxy up -d --build
docker compose ps
docker compose logs -f backend
```

Without `--profile proxy`, the frontend and backend listen only on
`127.0.0.1:3000` and `127.0.0.1:3001` (useful behind your own nginx, or for
local testing).

## Updating

```bash
git pull
docker compose --profile proxy up -d --build
```

`NEXT_PUBLIC_*` values are baked into the frontend at build time, so rebuild
after changing them.

## Single instance by design

Socket rooms live in the backend's memory, which keeps message delivery
fast. Run **one** backend container. If you ever need several, set
`SOCKET_REDIS_ADAPTER_ENABLED=true` and put a load balancer with sticky
sessions in front.
