# Development

## Setup

First things first, you'll need to fork and clone the repository to your local machine.

`git clone https://github.com/ecosyste-ms/funds.git`

The project uses ruby on rails which have a number of system dependencies you'll need to install.

- [ruby](https://www.ruby-lang.org/en/documentation/installation/)
- [postgresql 14](https://www.postgresql.org/download/)
- [redis 6+](https://redis.io/download/)
- [node.js 16+](https://nodejs.org/en/download/)

You will then need to set some configuration environment variables. Copy `env.example` to `.env.development` and customise the values to suit your local setup.

Once you've got all of those installed, from the root directory of the project run the following commands:

```
bin/setup
bin/dev
```

You can then load up [http://localhost:3000](http://localhost:3000) to access the service.

### Docker

Alternatively you can use the existing docker configuration files to run the app in a container.

Run this command from the root directory of the project to start the service.

`docker-compose up --build`

You can then load up [http://localhost:3000](http://localhost:3000) to access the service.

For access the rails console use the following command:

`docker-compose exec app rails console`

## Tests

The applications tests can be found in [test](test) and use the testing framework [minitest](https://github.com/minitest/minitest).

You can run all the tests with:

`rails test`

## Background tasks

Background tasks are handled by [sidekiq](https://github.com/mperham/sidekiq), the workers live in [app/sidekiq](app/sidekiq/).

Sidekiq is automatically run by `bin/dev`, but if you need to run it manually, run the following command:

`bundle exec sidekiq`

You can also view the status of the workers and their queues from the web interface http://localhost:3000/sidekiq

## Deployment

A container-based deployment is highly recommended, we use [dokku.com](https://dokku.com/).

Before switching traffic to the release that requires signed Open Collective callbacks, run `bin/rails funds:update_webhook_urls` from the new release with the production database and signing key. This updates each existing registration in place. If an update fails, rerun `bin/rails 'funds:update_webhook_urls[ID]'` with the fund ID from the error. Keep callback query strings out of proxy access logs because they contain the fund's credential.

## Configuration

Required environment variables:

- `OPENCOLLECTIVE_DOMAIN` - staging.opencollective.com or opencollective.com
- `OPENCOLLECTIVE_TOKEN` - A token for the Open Source Collective API
- `OPENCOLLECTIVE_PARENT_SLUG` - The parent collective id for the Open Source Collective API (e.g. `ecosystem-funds`)
- `PROXY_PARENT_COLLECTIVE_SLUG` - The parent collective slug for the proxy collectives (e.g. `ecosystems-funds-accounts`)
