# Auto Drive production

AWS resources for Auto Drive's production: the VPC, the backend and gateway
hosts, the database, the broker and the auth Lambda. It also installs nginx's
configuration on the two backend hosts. auto-drive's own workflow deploys the
backend services.

## nginx on the backends

`nginx.tf` installs nginx's configuration on both backend hosts from
`modules/auto-drive-nginx`, the templates staging's backends are installed from,
with production's names. The apply reaches each host over SSH as `ubuntu`, with
the key whose public half is `ssh_agent_identity` in your `user.auto.tfvars`
loaded in your SSH agent. The private backend goes first, and the public one only
if it succeeds. It runs again whenever a rendered file or the scripts change, so a
change to the templates reaches staging and production alike: apply staging first.

Each run:

1. checks nginx and certbot are installed, the certificate is trusted, in date and
   covers the site's names, and `/api/health` and `/hasura/healthz` answer through
   nginx, and changes nothing otherwise. It installs no packages and issues no
   certificate; certbot on the host renews it.
2. copies what it is about to replace to `/var/backups/auto-drive-nginx/`.
3. installs `nginx.conf` and the site, `sites-enabled/auto-drive`, and removes
   the files in `deploy.retire`, left from the hand-installed setup. nginx
   reloads only if `nginx -t` accepts the result, and finishes the requests it
   has in hand on the old configuration.
4. fetches the two paths again.

If any step fails, or the connection drops, the previous configuration goes back.
If that fails too, the apply says so, nginx keeps running what it last loaded, and
the copy from step 2 stays.

Besides its names, production's site differs from staging's in four inputs. The
S3 server also listens on the address behind the S3 name's own EIP, which serves
nothing else. `encoded_api_paths`, `partner_cors` and `s3_host_only` are off, as
in the hand-installed configuration. Those three are temporary: each goes once
production has it on too.

### Going back

If a deploy succeeds and something turns out broken, put back what it replaced
first, on the host, and look for the cause after. This takes the newest folder in
`/var/backups/auto-drive-nginx/`, named after its time in UTC, so check that is the
deploy you are undoing: one that failed has normally gone back by itself and left
none.

```bash
sudo bash -c 'b=$(ls -d /var/backups/auto-drive-nginx/*/ | tail -1) && [ -n "$b" ] && [ -f "${b}etc/nginx/nginx.conf" ] && rm -f /etc/nginx/sites-enabled/auto-drive && cp -a "${b}etc/." /etc/ && nginx -t && systemctl reload-or-restart nginx'
```

Terraform doesn't notice: a plan says there is nothing to do until the
configuration changes. Revert the change here too, so the next apply brings the
repo and the host back together. To deploy the same configuration again, plan
with `TF_CLI_ARGS_plan='-replace=module.nginx_public.null_resource.deploy[0]'`,
or `nginx_private`.
