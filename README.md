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

Pull requests from branches of this repository get their own clone of the Coolify `stage` environment. The database and files are copied from stage once, when the preview is created. Stage keeps running. Later pushes keep the data. The preview is removed when the pull request closes. Pull requests by bots are skipped.

**configure github**

```bash
gh secret set COOLIFY_TOKEN # read, write, deploy, delete
gh variable set COOLIFY_URL
gh variable set COOLIFY_PROJECT_UUID
gh variable set COOLIFY_DESTINATION_UUID
gh variable set PREVIEW_DOMAIN
```
