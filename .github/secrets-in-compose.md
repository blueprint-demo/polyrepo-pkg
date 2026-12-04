# Docker Compose 怎麼拿到密鑰的值

跑 `docker compose` 的服務需要密鑰時，用取值指令把 `docker compose` 包起來，值只留在這次執行的環境變數裡。不要把值寫成 `.env` 檔、`env_file:` 指到的檔案或 compose 檔裡的字面值。因為這些檔案留在磁碟上，會被 `git add` 帶進 commit，也會被備份和複製。

取值指令的名稱是組織值 `secretFetch.command`，這個倉的名稱是 `keyvoke`，下面的指令都用它。組織沒有給 `secretFetch` 時，這個名稱是空的，這份說明不適用，因為組織沒有取值服務。

## 啟動指令

```bash
keyvoke run --product <產品> --env <dev|stg|prod> --unit <單元> --declaration env.yml -- docker compose up -d
```

- `--product`、`--env`、`--unit` 決定讀哪一份模板，也就是組態倉的 `ops/workloads/templates/<環境>/<產品>/<單元>.yml`。
- `--declaration` 指到單元在程式倉的 env 宣告（`blueprint-shared.secrets.unit-env`）。宣告寫 `required: true` 的變數沒有值時，指令停下並指出變數名稱，`docker compose` 不會啟動。
- `--` 後面是要執行的指令。指令工具先登入、讀出變數，再把變數放進 `docker compose` 這個行程的環境，結束時丟掉 token。

## compose 檔怎麼接

compose 檔只寫變數名稱，不寫值：

```yaml
services:
  app:
    image: example/app:1.0.0
    environment:
      - DATABASE_URL        # 只寫名稱：compose 從啟動它的行程環境取值
```

- 要在 compose 檔裡展開時寫 `${DATABASE_URL}`。取值指令已經把它放進環境，compose 不需要 `.env` 檔。
- 宣告是 `file: true` 的變數，指令把值解開寫成一個私有的暫存檔，變數裡放檔案路徑。用 `volumes:` 把那個路徑掛進容器，例如 `- ${TLS_CERT}:/run/secrets/tls.pem:ro`。暫存檔在 `docker compose` 這個行程結束時刪除。用 `-d` 啟動後，容器重新建立時那個路徑已經不在，所以要長期掛載的檔案不走這條路，改由部署流程另外交付。
- 專案目錄裡有 `.env` 時，compose 會自動讀它。不要建立這個檔。倉庫的 `.gitignore` 已經排除 `.env`，但排除只防 commit，不防值留在磁碟上。

## 這個做法擋不住什麼

- 值進了容器的環境，`docker inspect` 與容器內的 `env` 看得到。能操作這台機器上 Docker 的人讀得到值。
- `docker compose config` 會把展開後的值印出來。不要把它的輸出貼進 issue 或 log。
- 取值指令只負責這次啟動。已經在跑的容器要換值時，重新執行上面的啟動指令。
