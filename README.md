# Craft CMS Boilerplate

> Personal boilerplate for Craft CMS projects.

## Features

- DDEV Integration for Local Development
- Application Configuration via Environment Variables
- Separate Host/PHP Setup for Control Panel
- Easy Coding Standard Integration for Code Style
- PHPStan Integration for Code Quality
- Application Cache via Redis
- Session Storage via Redis
- Queue Job Storage via Redis
- Various Control Panel Tweaks
- Upsun Configuration
- Vite+ Integration for Frontend Development
- Vue.js Integration for Frontend Development
- UnoCSS Integration for Styling

## Prerequisites

- Git
- DDEV
- Vite+
- Upsun

## Setup

**prepare configuration**

```bash
cp .env.development .env
```

**start containers**

```bash
ddev start
```

**install dependencies**

```bash
ddev composer install
ddev vp install
```

**build frontend**

```bash
ddev vp build
```

**install application**

```bash
ddev craft install
```

**import data**

```bash
upsun db:dump -o | ddev import-db
upsun mount:download --app=panel --mount=web/files --target=web/files
```

**open application**

```bash
ddev launch
```

## Development

**URLs**

- Frontend: https://craft.ddev.site/
- Panel: https://panel.craft.ddev.site/
- Mails: https://craft.ddev.site:8026/
- UnoCSS Inspector: https://craft.ddev.site:5173/__unocss/
- Vue Development Tools: https://craft.ddev.site:5173/__devtools__/

**start server**

```bash
ddev vp dev
```

**build bundle**

```bash
ddev vp build
```

**observe logs**

```bash
ddev logs --follow
```

## Previews

Pull requests from branches of this repository get their own clone of a Coolify environment, `stage` by default. All its applications and databases are cloned, and its domains, database hosts and passwords are replaced in the variables. PostgreSQL, MySQL and MariaDB need a backup schedule. Redis starts empty.

Data and files are copied once, when the preview is created. The source keeps running. Later pushes keep the data. The preview is removed when the pull request closes. Pull requests by bots are skipped.

Everything outside of Coolify, such as an S3 bucket, is shared with the source environment.

**configure github**

Create the GitHub environment `preview` and allow only the branch `main`. The Coolify token has to cover the whole team, since a token limited to a project cannot import the backup of another database.

Name the resources `<project>-<environment>-<service>`, e.g. `craft-stage-queue`. The clone is then called `craft-preview-1-queue`.

GitHub blocks `pull_request_target` in public repositories by default. Add an Actions policy that allows this event for `.github/workflows/preview.yaml`.

```bash
gh secret set COOLIFY_TOKEN --env preview # read, read:sensitive, write, deploy, delete
gh variable set COOLIFY_URL
gh variable set COOLIFY_PROJECT_UUID
gh variable set COOLIFY_DESTINATION_UUID # network of the previews
gh variable set PREVIEW_DOMAIN # app.stage.example.com becomes app-preview-1.<domain>
gh variable set COOLIFY_SOURCE_ENVIRONMENT # optional, default: stage
```
