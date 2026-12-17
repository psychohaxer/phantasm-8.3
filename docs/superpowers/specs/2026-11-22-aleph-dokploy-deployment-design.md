# Rancangan deploy aleph: Dokploy untuk CMMS dan TML-Sadang

Tanggal: 2026-11-22. Status: menunggu persetujuan.

## Maksud dan alasan

Aleph (VM Proxmox, 2,52 GiB RAM, 4 vCPU i7-3770S, disk 39 GB, Ubuntu 26.04) adalah server demo.
Pelanggan DWCS dan LMask mengakses demo lewat Cloudflare Tunnel. Dokploy **sudah terpasang** di
aleph (panel, Traefik, dockerd berjalan; sekitar 1,3 GiB RAM terpakai, 1,2 GiB tersedia, swap 2,8 GiB).

Proyek Phantasm yang berjalan di aleph hanya dua:

- **8504-cmms**: Laravel 11 + Next.js 16.
- **8505-tml-sadang**: Laravel 11 API + Next.js 16, basis data warisan 33 tabel.

Proyek lain (8501, 8502, 8503, 8601) tidak berjalan di aleph dan di luar lingkup ini.

Alasan utama: aleph terlalu kecil untuk membangun image (`next build`, `composer install`
melonjak di atas 1 GB). Seluruh build dilakukan di luar aleph, dan aleph hanya menarik image jadi
lalu menjalankannya.

## Tujuan

1. CMMS dan TML-Sadang berjalan di aleph lewat Dokploy, diakses lewat domain Cloudflare Tunnel.
2. Aleph tidak pernah menjalankan `docker build`.
3. Satu MariaDB dan satu Mosquitto bersama, dengan akun dan database terpisah per aplikasi.
4. Tetap muat di RAM aleph dengan margin (perkiraan tambahan ~0,7 GB dari 1,2 GiB tersedia).
5. Jalur build bisa dipindah ke GitHub Actions tanpa mengubah isi image atau konfigurasi Dokploy.

## Bukan tujuan

- API di TML-DMS dan penggantian query `sqlsrv_l3` di 8505 (proyek terpisah, lihat Batasan).
- Pemasangan di TML-DMS atau L3-Server.
- Grafana, subscriber MQTT untuk CMMS, dan integrasi Broadsens ke aplikasi (tahap berikutnya).
- Memperbarui `template/` dan skrip `create-project` Phantasm untuk proyek baru.
- GitHub Actions untuk aplikasi (jalur manual dulu).
- Domain, SSL, atau akses publik ke panel Dokploy (port 3000).

## Anti-tujuan (dianggap gagal walau secara teknis jalan)

- Aleph kehabisan RAM (OOM) saat deploy atau saat dipakai demo.
- Port MQTT atau panel Dokploy terbuka ke internet.
- Kata sandi, token, atau `APP_KEY` masuk ke Git.
- Data pabrik (`database/data.sql`, 71 MB) masuk ke repositori publik.
- Image di server berbeda dari commit di Git tanpa bisa ditelusuri.

## Batasan

- RAM aleph 2,52 GiB (1,2 GiB tersedia). Perkiraan kasar, belum diukur: MariaDB ~0,2 GB,
  Mosquitto ~0,01, cloudflared ~0,05, tiap backend Laravel ~0,08, tiap frontend Next.js ~0,12.
- GHCR paket gratis: kuota paket privat 500 MB penyimpanan dan 1 GB transfer per bulan
  (GitHub menyatakan GHCR "saat ini gratis" dengan pemberitahuan sebulan sebelum berubah).
- Tidak ada internet publik inbound ke aleph; hanya Cloudflare Tunnel (keluar) dan tailnet.
- 8505: **25+ endpoint membaca langsung dari SQL Server L3** lewat koneksi `sqlsrv_l3`.
  L3-Server tidak ada di tailnet, jadi dari aleph jalur itu belum tersedia. Pengguna yang membangun
  rute ke L3 (API di TML-DMS atau cara lain) dan memutuskan caranya nanti.
- 8505 belum punya repositori Git (`src/` tanpa `.git`).
- Repo kit `phantasm-8.3` punya perubahan yang belum di-commit (`README.md`, `create-project.sh`).
  Pekerjaan ini tidak boleh menimpanya.

## Pendekatan yang dipertimbangkan

| | Deskripsi | Trade-off |
|---|---|---|
| A. Build di aleph | Dokploy menarik Git dan membangun | Paling sederhana, tetapi OOM dan disk penuh. Ditolak. |
| **B. Build di PC, push ke GHCR, aleph menarik (dipilih)** | Skrip `release.ps1` di SUPERWOLF-PC | Ringan di server, tanpa belajar CI. Bergantung pada PC menyala dan disiplin. |
| C. GitHub Actions dari awal | Build otomatis saat push | Ideal jangka panjang, tetapi pengguna belum mempelajarinya. Jalur lanjutan. |

Dipilih oleh pengguna: **B sekarang, C nanti** (jalur campuran per proyek boleh, asal satu proyek
hanya punya satu jalur aktif pada satu waktu).

Pendekatan untuk image PHP: **satu image dasar produksi bersama** `phantasm-php:8.3-web`
(nginx + php-fpm + opcache + entrypoint) di kit Phantasm, dibangun oleh workflow yang sudah ada.
Image aplikasi tinggal menambah kode dan `vendor`. Alasan: layer dasar publik tidak memakan
kuota 500 MB GHCR privat, dan semua proyek Phantasm mendapat tuning yang sama. Alternatif
(menyalin `docker/` ke tiap proyek) ditolak karena menduplikasi dan memperbesar image privat.

## Rancangan

### Gambaran

```
SUPERWOLF-PC                 GitHub / GHCR                    aleph (Dokploy)
release.ps1 ──push──►  ghcr.io/<pemilik>/<app>:<sha>  ◄─pull── Compose (image saja)
      │                                                          │
      └── API Dokploy (lewat tailnet) ── "deploy" ───────────────┘

Internet ► Cloudflare ► cloudflared ► Traefik ► cmms-frontend ─► cmms-backend ─┐
                                              ► tml-frontend  ─► tml-backend ──┤► MariaDB
Gateway Broadsens / bridge ──(tailnet, 1883)──► Mosquitto                       │
```

### 1. Image dasar `phantasm-php:8.3-web` (repo kit)

- `infra/php-base/Dockerfile.web`: `FROM ghcr.io/psychohaxer/phantasm-php:8.3`, tambah nginx,
  supervisord, su-exec, opcache; berkas `docker/` (nginx, supervisord, php-fpm, php.ini, entrypoint).
- Isi berasal dari yang sudah diuji di CMMS (commit `9357ece`, folder `backend/docker/`),
  dengan tuning hemat RAM: `pm = ondemand`, `max_children` kecil (~4), `opcache.memory_consumption` ~64.
- Entrypoint: tunggu DB siap, `migrate --force` hanya bila `RUN_MIGRATIONS=true`, cache
  config/route/event/view, jalankan sebagai root (supervisord) atau www-data (perintah lain).
- Workflow `docker-publish.yml` menambah langkah build-push untuk tag `8.3-web` setelah tag `8.3`.
- Tag dasar diterbitkan oleh workflow GitHub (otomatis, `GITHUB_TOKEN`); tidak perlu token pribadi.
  Image publik.

### 2. Image aplikasi

- **cmms-backend**: tahap `vendor` (composer `--no-dev`), lalu `FROM ...:8.3-web` dan salin kode.
  Pemeriksaan kesehatan `/api/health`.
- **cmms-frontend**: Dockerfile Next.js standalone yang sudah ada. `INTERNAL_API_URL` dikirim
  sebagai build arg (nilai dihitung saat build).
- **tml-backend**: seperti cmms-backend, ditambah ekstensi `sqlsrv`/ODBC 18 dari `Dockerfile.backend`
  yang sudah ada. Tetap disertakan agar tidak perlu membangun ulang bila jalur ke L3 sudah ada.
- **tml-frontend**: Dockerfile Next.js standalone, dengan rewrite `/api/*` dan `/storage/*`,
  `NEXT_PUBLIC_SIMULATED_DATE` **tidak diset**.
- Nama: `ghcr.io/<pemilik>/<proyek>-backend|frontend:<sha-commit>` dan `:latest`.
  Pemilik: `lmask-software` untuk CMMS; pemilik 8505 ditentukan pengguna (lihat Terbuka).
  Image aplikasi **privat**.

### 3. Skrip rilis

- Satu `deploy/release.ps1` per repo, dijalankan di SUPERWOLF-PC: tolak jika `git status` tidak
  bersih; tag = SHA commit pendek; `docker build` tiap Dockerfile; `docker push` tag SHA dan
  `latest`; panggil API Dokploy untuk men-deploy compose terkait.
- Rahasia hanya dari variabel lingkungan PC (`DOKPLOY_API_KEY`, `DOKPLOY_URL`, ID compose);
  login GHCR sekali dengan `docker login`.
- Isi skrip sama dengan langkah yang kelak dipindah ke workflow GitHub Actions.

### 4. Compose untuk aleph

- Satu berkas per proyek, **hanya `image:`** (tanpa `build:`), `pull_policy: always`, tanpa `ports`
  dan tanpa `container_name`. Letaknya `deploy/docker-compose.aleph.yml` di repo proyek.
- Compose `docker-compose.yml` build-di-server yang sudah di-push untuk CMMS **dihapus dan
  digantikan**, supaya tidak ada yang membangun di server karena salah klik.
- Dokploy: Compose Type Docker Compose, sumber Git, jalur ke berkas itu, Isolated Deployment aktif.
- Backend bergabung ke `dokploy-network` agar menjangkau MariaDB; frontend tidak.
- Nama service unik per proyek (`cmms-backend`, `tml-backend`) karena berbagi `dokploy-network`.
- **Scheduler CMMS**: tidak ada container; satu Schedule Job Dokploy (tipe Compose Job,
  `* * * * *`) menjalankan `su-exec www-data php artisan schedule:run`. 8505 tidak punya jadwal.
- Tidak ada worker antrean (`QUEUE_CONNECTION=sync`, tidak ada job).

### 5. Infrastruktur bersama di Dokploy

- **MariaDB**: service database bawaan Dokploy, `innodb_buffer_pool_size` ~128M,
  `performance_schema` mati, `max_connections` kecil. Database `cmms` (user `cmms`) dan
  `tml_sadang` (user `tml_sadang`); tidak ada aplikasi memakai root.
  Backup terjadwal ke S3 (Cloudflare R2 disarankan) bila pengguna menyiapkan akunnya.
- **Mosquitto**: image `eclipse-mosquitto:2`. `allow_anonymous false`, satu akun per klien
  (gateway Broadsens, bridge, nanti CMMS), ACL topik per akun. Port 1883 **hanya diikat ke IP tailnet
  aleph** (mode Compose, bukan Application), ditambah ACL Tailscale yang membatasi sumbernya.
  Tanpa TLS di dalam tailnet. Gateway Broadsens diatur lewat "Use external broker" dengan nama
  gateway dan client ID unik, QoS 1; mulai dari Single JSON, trend, dan alarm, **bukan** Live data.
- **cloudflared**: satu container di Dokploy memakai token tunnel; nama host publik mengarah ke
  Traefik. Let's Encrypt di Dokploy dimatikan (Cloudflare yang menangani HTTPS). Panel Dokploy
  (3000) hanya lewat tailnet.

### 6. Penyiapan data 8505

- `database/schema.sql` dan `data.sql` diimpor sekali ke database `tml_sadang` (lewat salinan
  file via tailnet lalu `mariadb <` di container); **tidak** dimasukkan ke Git.
- Migrasi Laravel hanya menambah 4 tabel (`users`, `cache`, `jobs`, `personal_access_tokens`);
  tabel warisan bernama `user` tidak bentrok. `RUN_MIGRATIONS=true` aman.

### 7. Penghematan RAM dan disk

- PHP-FPM ondemand; Node `--max-old-space-size` dibatasi untuk frontend (~192 MB).
- Rotasi log Docker (`json-file`, `max-size` 10m, `max-file` 3) di aleph.
- Pembersihan image lama berkala (`docker image prune`).

### 8. Urutan kerja

1. Kit: tambah `Dockerfile.web` dan langkah workflow; push; pastikan tag `8.3-web` terbit publik.
2. CMMS: sesuaikan Dockerfile ke `8.3-web`, tambah `deploy/` (compose aleph + `release.ps1`), hapus compose lama.
3. 8505: inisialisasi Git (privat), tambah Dockerfile dan `deploy/`, siapkan konfigurasi frontend.
4. Aleph: MariaDB, akun Mosquitto, cloudflared, lalu deploy CMMS, impor data 8505, deploy 8505.
5. Ukur RAM setelah tiap tahap (`free -h`); berhenti dan evaluasi jika `available` di bawah ~400 MiB.

## Pilihan yang kubuat sendiri (mohon diperiksa)

- Image dasar bersama (bukan menyalin `docker/` ke tiap proyek).
- Scheduler lewat Schedule Job Dokploy, bukan container `schedule:work`.
- `sqlsrv` tetap ada di image 8505 meski jalur ke L3 belum ada.
- Tanpa TLS di Mosquitto karena traffic hanya di tailnet.
- Cloudflare R2 sebagai tujuan backup (opsional, bisa diganti).
- Compose lama CMMS dihapus.

## Terbuka (hanya pengguna yang bisa menjawab)

1. **Pemilik GitHub untuk repo 8505**: `lmask-software` atau `psychohaxer` (menentukan nama image dan siapa yang membuat repo).
2. **Nama domain di Cloudflare** untuk demo (mis. `cmms.<domain>`, `tml.<domain>`), dan apakah tunnel sudah ada.

## Diserahkan ke pembangun

- Format persis API Dokploy untuk men-deploy Compose (`compose.deploy`), dan cara mendapatkan ID-nya.
- Tujuan tunnel di Cloudflare (Traefik `dokploy-traefik:80` atau alternatif) dan penyesuaian Host.
- Apakah `docker exec` Schedule Job Dokploy berjalan sebagai root (karena itu `su-exec www-data`).
- Cara mengikat port 1883 ke IP tailnet pada Compose Dokploy, dan Tailscale ACL-nya.
- Nilai tuning FPM dan MariaDB sesuai pengukuran nyata.
