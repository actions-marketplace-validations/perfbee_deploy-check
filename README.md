# PerfBee deploy check

A GitHub Action that checks your live site after a deploy. [PerfBee](https://perfbee.com) crawls the site, compares it
with the previous crawl and writes on the run's page what got worse: pages that search engines may no longer show, pages
that answer an error, new broken links.

It reports and lets the job pass. Ask for `fail-on: errors` when you want it to fail.

```yaml
jobs:
  deploy:
    # your own deploy job

  perfbee:
    needs: deploy
    runs-on: ubuntu-latest
    timeout-minutes: 45
    permissions: {}
    steps:
      - uses: perfbee/deploy-check@v1
        with:
          site: https://your-site.com
          api-key: ${{ secrets.PERFBEE_API_KEY }}
```

## Set up

1. Create a PerfBee account; [a free one](https://dashboard.perfbee.com/login?from=github&mode=signup&utm_source=github&utm_medium=deploy-check) works. Add your site to My Sites.
2. In PerfBee, open Settings > API keys and create a key with the `crawl` scope.
3. In your GitHub repository, open Settings > Secrets and variables > Actions and save the key as `PERFBEE_API_KEY`.
4. Add the job above after your deploy job.

The first run is the starting point. The next one is compared with it.

## What it finds

| Level | What changed since the previous crawl |
|---|---|
| Error | The start page cannot be read, for example because robots.txt closes the site |
| Error | Pages that now carry `noindex`, are blocked by robots.txt or answer an error |
| Error | Pages whose canonical now names another address |
| Error | New broken links and missing files on the site itself |
| Warning | Pages that answer 503 or nothing, and pages the crawl no longer finds. An error when it is half of the site. |
| Warning | New broken links to other sites |
| Listed only | Changed titles, descriptions and canonicals, and pages that now redirect |

A problem that was already there is not listed again. A start page that cannot be read is the one exception.

## Inputs

| Input | Default | |
|---|---|---|
| `site` | required | The site's address, or its id in PerfBee |
| `api-key` | required | A key with the `crawl` scope, from a secret |
| `fail-on` | `never` | `never`, `errors` or `warnings` (errors fail the job too) |
| `mode` | `full` | `full`, or `fast` to compare links and what they answer, not what is on the pages |
| `max-pages` | `500` | Pages to check at most |
| `timeout` | `1800` | Seconds to wait for the crawl. Keep the job's `timeout-minutes` 15 minutes above it |

## Outputs

| Output | |
|---|---|
| `result` | `ok`, `warnings`, `errors`, `no_previous` (the first crawl) or `not_checked` |
| `errors`, `warnings` | How many of each |
| `report-url` | The crawl report in PerfBee |

## Sites that Vercel deploys

Vercel tells GitHub when a deploy is done. Start the check from that event:

```yaml
name: PerfBee deploy check
on: deployment_status

jobs:
  perfbee:
    if: github.event.deployment_status.state == 'success' && startsWith(github.event.deployment_status.environment, 'Production')
    runs-on: ubuntu-latest
    timeout-minutes: 45
    permissions: {}
    steps:
      - uses: perfbee/deploy-check@v1
        with:
          site: https://your-site.com
          api-key: ${{ secrets.PERFBEE_API_KEY }}
```

## Good to know

- The check runs after the deploy. A failed job does not take the deploy back.
- When the check cannot finish, it says "Not checked" with the reason and the job passes. That includes a key or a site that
  PerfBee does not accept, so an expired key never blocks a deploy. The output `result` is then `not_checked`. Only an input
  that is missing or has an impossible value stops the job.
- On a site with more pages than `max-pages`, a broken link that the previous crawl had not checked may be an old one. It is a
  warning, not an error.
- Every check is a crawl and uses PerfBee credits for the pages it reads. A new key may use 2,000 credits a day unless you
  pick another number, which is 4 checks of 500 pages.
- Crawls of one site must be 10 minutes apart. A deploy inside that time is not checked, and the next check covers both.
- PerfBee crawls from its own cloud. It cannot reach a private network, and it does not read your code.

## Other CI systems

`deploy-check.sh` is the whole check. It needs `bash`, `curl` and `jq`, and its settings are listed at the top of the file.
There are examples for [Azure Pipelines](examples/azure-pipelines.yml) and [GitLab CI](examples/gitlab-ci.yml).

[Documentation](https://perfbee.com/developers/recipes#check-a-site-after-every-deploy) ·
[Support](mailto:support@perfbee.com) · MIT license
