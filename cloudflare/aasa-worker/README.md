# Triptych Apex AASA Worker

Serves `/.well-known/apple-app-site-association` on the apex domain `purplehatstands.com` so iOS
authorizes native Passkeys (`ASAuthorizationPlatformPublicKeyCredentialProvider`) for
`WEBAUTHN_RP_ID=purplehatstands.com`.

## Deploy

1. Ensure the apex `purplehatstands.com` has a **proxied** (orange cloud) DNS record in Cloudflare
   (e.g. an `AAAA` record pointing to `100::` if no origin web server exists on the apex; MX
   records for mail are unaffected).
2. Deploy the worker:
   ```bash
   cd cloudflare/aasa-worker
   npm install
   npm run deploy
   ```
3. Verify direct origin and Apple's AASA CDN:
   ```bash
   curl -i https://purplehatstands.com/.well-known/apple-app-site-association
   curl -i https://app-site-association.cdn-apple.com/a/v1/purplehatstands.com
   ```
   Both should return `200 OK`, `content-type: application/json`, and
   `{"webcredentials":{"apps":["7B2GP77Y4A.com.davidsansome.triptych"]}}`.
