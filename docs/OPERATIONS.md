# 运维手册

本文写给运行 relhub 服务端的人：部署、发布、渠道与回滚、中国大陆镜像、密钥、备份和排错。接入方（应用开发者）请看站点上的 `/docs`。

## 1. 部署形态（moon）

relhub 跑在 moon 的容器平台上（HinaKalo/moon-infra）：推送到 `main` → GitHub Actions 跑测试和安全扫描 → 构建镜像推到 GHCR → moon-deployd 拉取、健康检查、失败自动回滚。

| 项 | 位置 |
|---|---|
| 项目目录 | `/srv/apps/release-publish/`（`compose.yaml` 由部署写入，`app.port` 是分配的本机端口） |
| 数据目录 | `/srv/apps/release-publish/data/`，容器内 `/data`，属主 uid 65532 |
| 私密配置 | `/srv/apps/release-publish/secrets.env`（模板见 `deploy/secrets.env.example`，不进 Git） |
| 兼容路径 | `/var/lib/release-publish` → 指向上面的数据目录（旧脚本的 `-data` 参数照常可用） |
| 公网入口 | `https://release.moonl.cloud`：`/etc/caddy/Caddyfile` 里 `release.moonl.cloud` 站点末尾的 `reverse_proxy 127.0.0.1:<app.port>`；平台另外自动生成 `https://release-publish.moonl.cloud` |
| 宿主 CLI | `/usr/local/bin/relhub`：包装脚本，自动把 `RELHUB_URL` 指向容器端口，再调用同一个 Zig 二进制 |
| 香港边缘 | `time` 上的 Caddy 反代 `release.moonl.cloud`，并缓存安装包（moon-edge-mirror），与本服务无耦合 |

容器内监听 `0.0.0.0:8080`（`RELHUB_LISTEN_ANY=1`），compose 只把端口发布到宿主回环地址，TLS 由 Caddy 终止。

常用命令（在 moon 上）：

```sh
docker compose -p release-publish ps
docker logs --tail 100 release-publish-app-1
curl -fsS http://127.0.0.1:$(cat /srv/apps/release-publish/app.port)/healthz
relhub verify -data /var/lib/release-publish        # 离线校验所有签名与校验和
```

改了 `secrets.env` 后执行 `docker compose -p release-publish restart` 生效（或重新部署）。

## 2. 发布

在 moon 本机（自动用数据目录里的管理员 token）：

```sh
relhub publish -data /var/lib/release-publish -app moonchat -platform win-x64 \
  -version 0.5.7 -code 507 -file moonchat-0.5.7-win-x64.zip -notes-file notes.md
```

在其他机器或 CI：给每个应用签发只能操作它的 token，再用 CLI 或 curl：

```sh
relhub token create -name ci-moonchat -app moonchat     # 明文只显示这一次
RELHUB_URL=https://release.moonl.cloud RELHUB_TOKEN=rl_… relhub publish -app moonchat …
```

<a id="ci-里发布"></a>**CI 里发布**：一条 curl 即可，字段在前、文件在后，服务端会在接收文件前就拒绝过低的 versionCode：

```sh
curl -fsS -X POST "https://release.moonl.cloud/v1/apps/moonchat/android/releases" \
  -H "Authorization: Bearer $RELHUB_TOKEN" \
  -F versionCode=409 -F versionName=0.4.9 -F notes='…' -F file=@app-release.apk
```

带 `Content-Length` 的上传（CLI、curl `-F`）直接流式写盘，上限是 `RELHUB_MAX_SIZE`（默认 2G）；分块传输（`Transfer-Encoding: chunked`）的请求体会先缓存在内存里，上限 256 MiB。

每个平台默认保留最新 5 个版本（被渠道引用的版本永远保留），`relhub serve -keep -1` 关闭清理。

## 3. 渠道、强制更新、回滚

```sh
relhub channel promote -app moonchat -platform win-x64 -channel stable -code 506   # 回滚 = promote 旧版本
relhub channel min     -app moonchat -platform win-x64 -channel stable -min 504    # 低于 504 的客户端必须更新
relhub yank   -app moonchat -platform win-x64 -code 505 -reason "崩溃"             # 撤回（不能撤回渠道正在提供的版本）
relhub app delist -id clipbridge                                                    # 整个应用对匿名访问者下架
```

发了坏版本：先 promote 回上一个好版本，再 yank 坏版本；已装上坏版本的客户端只能靠发布更高 versionCode 的修复版。

## 4. 中国大陆下载加速

配置在 `secrets.env`（`RELHUB_CN_S3_*`，见模板）。开启后：

- 后台每当发布、promote、撤回、下架发生时（以及每 5 分钟）同步一次：把**所有渠道当前提供的安装包**按 SHA-256 存到桶里（`<prefix><sha256>/<文件名>`），并**删除不再被任何渠道提供的对象**。桶里永远只有"当前版本"，不会累积历史版本；超出 `RELHUB_CN_MAX_SIZE`（默认 8G）时优先保留最新发布的包，其余回源下载。
- 下载请求（`…/latest/download`、`…/releases/{code}/download`）来自中国大陆地址时，返回 302 到一个预签名 URL（默认 1 小时有效），桶本身保持私有。其他地区照常从 moon 直接下载。
- 判断依据：`X-Forwarded-For` 的第一个地址查内置的 APNIC 中国大陆地址表（`src/cn_ip.txt`，用 `scripts/update-cn-ip.py` 更新）。来自可信边缘（`RELHUB_EDGE_IPS`）的请求用边缘传来的 `X-Moon-Client-IP`，没有时按 `RELHUB_EDGE_REGION` 处理。
- 手动指定：下载链接加 `?mirror=cn` 强制走镜像，`?mirror=origin` 强制回源。
- 客户端照常校验 SHA-256，镜像只负责速度，不参与信任。

查看状态：`docker logs release-publish-app-1 | grep "mainland mirror"`。

## 5. 管理面板

`/admin`，密码的 PBKDF2 哈希放在 `secrets.env` 的 `RELHUB_ADMIN_PASSWORD_HASH`（`relhub admin hash-password` 生成）。没配置时面板关闭，API 和 CLI 不受影响。会话 12 小时，同一来源 15 分钟内错 5 次会被暂时拒绝。

## 6. 密钥与备份

- `data/keys/signing.ed25519` 是签名私钥。**丢了它，所有固定了公钥的客户端都无法再验证新版本。** 它和 `admin.token` 一起包含在数据目录里，备份数据目录即可（moon 的整机备份覆盖 `/srv/apps`）。
- 密钥轮换：先在数据目录副本上 `relhub keys rotate`，把新公钥发进各应用、等客户端更新后，再在正式环境轮换并重启；重启时服务端会用新密钥重签所有渠道清单，旧公钥留在 `keys/retired/` 继续被信任。
- 签发的 token 只存哈希（`tokens.json`）；泄露时 `relhub token revoke -id <ID>`。

## 7. 排错

| 现象 | 处理 |
|---|---|
| `/healthz` 返回 503 `degraded` | 输出里列出了缺失或大小不对的安装包；`relhub verify` 给出完整清单。 |
| 发布返回 409 | versionCode 没有比该平台发布过的最大值（含已撤回）更大。 |
| 发布返回 413 | 超过 `RELHUB_MAX_SIZE`；分块上传超过 256 MiB 时改用带 Content-Length 的上传（CLI、curl `-F`）。 |
| 大陆用户仍走 moon | 看日志里镜像是否同步成功；`?mirror=cn` 试一次；确认请求的客户端地址（边缘是否传了 `X-Moon-Client-IP`）。 |
| 管理面板显示未启用 | `secrets.env` 里缺 `RELHUB_ADMIN_PASSWORD_HASH`，加上后重启容器。 |
