# 版控流程範本

導入版控流程時，下表的檔案隨 base 範本組進倉庫。每個檔案都是起點，依倉庫的設定調整佔位符 `{...}`。

| 檔案 | 用途 |
| :--- | :--- |
| `.github/PULL_REQUEST_TEMPLATE.md` | PR 內文的動機、變更、影響、驗證四段，最後一段放關聯 trailer。squash 後 PR 內文就是 commit 內文，所以和 commit 訊息同一份格式 |
| `.github/ISSUE_TEMPLATE/*.yml` | bug、feature、hotfix 三種 Issue |
| `releases/release-plan.md` | 一版一份的發布規劃範本，複製成主檔的 `releases/release-plan-v{X.Y.Z}.md`。維護型發布規劃由 `scripts/release/plan.sh maintenance` 寫出，不從這份範本複製 |
| `.github/CODEOWNERS.example` | 複製成 `.github/CODEOWNERS`，列出版號與發布相關檔案的審查者。`scripts/hooks/pre-push` 也讀它，推上 main 的變更碰到這些路徑時擋下，改走 PR |
| `scripts/hooks/commit-msg`、`scripts/hooks/pre-push` | 訊息格式與 AI 平台署名的檢查，推送預設分支前再查一次推送範圍的訊息並跑建置測試。`scripts/setup/git-hooks.sh` 在 `.git/hooks/` 放兩個轉呼叫檔交給它們，不設倉內的 `core.hooksPath`，所以機器的全域 hook 照常跑。它由 `pnpm install` 的 `prepare` 執行，使用者在自己的終端機執行（代理執行會被權限規則擋下） |
| `.github/workflows/main-commit-check.yml` | 每天核對預設分支前一天的 commit 訊息格式與 AI 平台署名，呼叫 `scripts/ci/check-main-commits.sh` |
| `.github/workflows/pr-message.yml` | PR 標題與內文的同一組檢查，squash 後標題與內文就是 commit 訊息 |
| `.github/actions/app-token/action.yml` | 取 GitHub App 安裝權杖的共用步驟。所有 workflow 都呼叫它，倉庫裡只有這個檔案把私鑰交給 `actions/create-github-app-token`。私鑰的來源在這裡切換，workflow 不用改 |
| `.github/actions/<stepDir>/action.yml` | 組織有取值服務（組織值 `secretFetch`）時才組出。呼叫安裝步驟後取值。目錄名由組織值 `secretFetch.stepDir` 決定，沒給時是 `fetch-secrets` |
| `.github/actions/<installStepDir>/action.yml` | 組織有取值服務（組織值 `secretFetch`）時才組出。只安裝取值指令並核對 sha256，取值步驟呼叫它；組織給了 `secretFetch.syncDeployments` 時，ops 倉的模板同步 workflow 也呼叫它，所以安裝程式只有這一份。目錄名由組織值 `secretFetch.installStepDir` 決定，沒給時是 `install-secret-command` |
| `scripts/setup/github-repo-settings.sh`、`scripts/setup/github-repo-settings.json` | 把倉庫鎖定成只允許 squash 合併、合併後刪分支，並設定 Actions 產物與 log 的保留天數。值寫在旁邊的 JSON。可以一次指定多個倉。`--dry-run` 只印要送的請求，套用前先讀現值，已相同的設定不送 |

訊息檢查的腳本在 `scripts/ci/`：`check-pr-title.sh`、`check-commit-body.sh`、`check-main-commits.sh` 與 `ai-attribution-list.txt`。

`pre-push` 檢查推上 main 的 commit：訊息格式與 AI 平台署名、每個 commit 只動一個發布單元、不碰 `.github/CODEOWNERS` 列的治理路徑、沒有破壞性變更，通過後跑 `scripts/ci/run-affected.sh` 的 lint、build、test。轉呼叫檔交給所在工作樹根的 `scripts/hooks/<name>`，所以在 linked worktree 裡跑的是那個 worktree 自己的 hook。機器設了全域 `core.hooksPath` 時，git 只跑全域那組，那組會轉給 `.git/hooks/<name>` 時，倉的 hook 才會跑。

每日核對 workflow 的 runner 讀倉庫變數 `LINUX_RUNNER`，沒設時用 self-hosted 的 `self-hosted-linux`。改用其他 runner 時，只要有 git 與 bash 4 就能跑。倉庫沒有 self-hosted runner 時，把 `LINUX_RUNNER` 設成 `ubuntu-latest`。

Issue 與 PR 範本取自 git-flow-template，label 與分支前綴是它的預設值，倉庫的設定不同時照設定替換。PR 範本的 `Closes #N` 依目標分支換關鍵字，目標是發布分支（hotfix）時寫 `Refs #N`。

## GitHub App 的私鑰從哪裡來

組織值 `appKeySource` 決定共用步驟 `.github/actions/app-token` 的私鑰來源，三種值各有代價。改這個值後重新組出倉庫，workflow 的 `uses: ./.github/actions/app-token` 行不變。切換來源時，workflow 傳給共用步驟的 `app-secret` 輸入行會出現或消失，共用步驟的內容和 job 的 `permissions` 也跟著變。

| `appKeySource` | 私鑰放哪裡 | 代價 |
| :--- | :--- | :--- |
| `github-secret`（沒給時的預設） | 每個倉的 GitHub Actions secret，名稱是 `RELEASE_PLEASE_APP_PRIVATE_KEY` | 每個倉都要設一份，換私鑰要逐倉更新。不需要取值服務，所以取值服務停機時照常運作 |
| `secret-fetch-step` | 取值服務。job 先用 OIDC 登入取值，再把私鑰交給 `actions/create-github-app-token` | 倉庫不存私鑰，換私鑰只改一處。但 job 要 `permissions: id-token: write`，每次取權杖都依賴取值服務在線，也依賴下載取值指令的那個 release |
| `cloud-secret-manager` | 雲端的 secret manager | 目前沒有範本，組出時會失敗並說明這個來源還沒有範本，不能選 |

使用 `secret-fetch-step` 時，私鑰從哪個部署取，由組織值 `secretFetch.syncDeployments` 裡 `secretFetch.appKey.env` 那個環境對到的部署決定，因為模板同步把私鑰寫進的就是那個部署。沒給 `syncDeployments` 時從 prod 部署取。給了 `syncDeployments` 卻沒列 `appKey.env` 的環境時，組出倉庫會失敗並指出缺哪個環境，組織倉的 `check-org-values.mjs` 也會擋下。

使用 `secret-fetch-step` 時有兩個限制：

- 部署取值服務本身的倉不能用它，因為這個倉要先有取值服務才取得到私鑰。這種倉在組織倉清單標 `deploysSecretService: true`，組出時固定用 `github-secret`，檢查腳本也會擋下相反的組法。
- 取值服務上的 CI 綁定，prod 的值目前只能限定一個 ref。只有那個 ref 上的 run 取得到 prod 的值。私鑰放在 prod，所以發布分支的 push、tag push、其他分支的 workflow_dispatch 與 pull request 觸發的 run，都取不到 App 權杖，stg 與 dev 的值照常。綁定能列多個 ref 樣式之前，選 `secret-fetch-step` 的組織要先確認自己 workflow 的所有觸發都在那個 ref 上，否則先用 `github-secret`。

取值服務停機時，改回 GitHub secret：

1. 把組織值 `appKeySource` 改成 `github-secret`。
2. 在每個要用 App 權杖的倉設 secret `RELEASE_PLEASE_APP_PRIVATE_KEY`（`gh secret set RELEASE_PLEASE_APP_PRIVATE_KEY -R <owner>/<repo>`），值是 App 的私鑰。
3. 重新組出倉庫，並把組出的檔案推進各倉。

取值服務恢復後，把 `appKeySource` 改回 `secret-fetch-step`，重新組出即可，倉裡的 secret 可以保留或刪除。
