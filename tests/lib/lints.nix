# Pure contract checks against the PRODUCTION values the VM suites must
# override away. Each is a derivation that fails its build on violation, so
# `nix-build tests -A checks.lints` is the whole gate.
#
# The failures these were written for are the numbered findings in ./README.md.

{
  pkgs,
  lib,
  vpsConfig,
  servicesConfig,
  # servicesConfig plus nixos/hardware-configuration.nix (fileSystems and grub
  # stubbed — see default.nix). Needed because the VM suites replace the
  # hardware config, so its tmpfiles rules are otherwise never evaluated.
  servicesFullConfig,
  images,
  # attrNames of default.nix's `suites`, for run-sh-suite-parity (keys only —
  # laziness keeps this from forcing any suite derivation).
  suiteNames,
}:

let
  # Helpers

  inherit (pkgs) runCommand;

  py = "${pkgs.python3.withPackages (p: [ p.pyyaml ])}/bin/python3";

  repo = ../..;

  # A path, not a string: only the one file is copied to the store, and a
  # string argument cannot smuggle an out-of-store path into a lint.
  overviewMd = repo + "/docs/services.md";

  # Discovered rather than listed, so a new stack is covered by existing.
  stackNames = lib.attrNames (
    lib.filterAttrs (n: t: t == "directory" && builtins.pathExists (repo + "/stacks/${n}/compose.yaml")) (
      builtins.readDir (repo + "/stacks")
    )
  );

  composeFiles =
    (map (n: {
      stack = n;
      path = repo + "/stacks/${n}/compose.yaml";
      dir = repo + "/stacks/${n}";
    }) stackNames)
    ++ [
      {
        # The deploy plane: a root-level compose, not under stacks/.
        stack = "komodo";
        path = repo + "/komodo/compose.yaml";
        dir = repo + "/komodo";
      }
      {
        # The git root, run by the host for the same reason.
        stack = "forgejo";
        path = repo + "/forgejo/compose.yaml";
        dir = repo + "/forgejo";
      }
      {
        stack = "authentik";
        path = repo + "/headscale-vps/authentik/compose.yaml";
        dir = repo + "/headscale-vps/authentik";
      }
    ];

  # Keys of a dotenv file (the secrets.example.env templates), or null when it
  # does not exist (stack-env-drift must tell "file absent" from "file empty").
  dotenvKeys =
    path:
    if builtins.pathExists path then
      lib.filter (s: s != "" && !lib.hasPrefix "sops_" s) (
        map builtins.head (
          lib.filter (m: m != null) (
            map (l: builtins.match "^([A-Za-z_][A-Za-z0-9_]*)=.*" l) (
              lib.splitString "\n" (builtins.readFile path)
            )
          )
        )
      )
    else
      null;

  # Keys of an encrypted secrets JSON, or null when it does not exist. sops
  # encrypts JSON VALUES and leaves KEYS plaintext; "sops" is its metadata.
  jsonKeys =
    path:
    if builtins.pathExists path then
      lib.filter (k: k != "sops") (lib.attrNames (builtins.fromJSON (builtins.readFile path)))
    else
      null;

  # The keys a stack's env.nix BUILDS (never stored): evaluated with inert
  # stand-ins for its two readers.
  builtKeys =
    dir:
    let
      f = dir + "/env.nix";
    in
    if builtins.pathExists f then
      lib.attrNames (
        import f {
          secret = _: "";
          shared = _: "";
        }
      )
    else
      [ ];

  manifest = pkgs.writeText "compose-manifest.json" (
    builtins.toJSON (
      map (c: {
        inherit (c) stack;
        path = "${c.path}";
        hasSecrets = builtins.pathExists (c.dir + "/secrets.sops.json");
        secretsKeys = jsonKeys (c.dir + "/secrets.sops.json");
        exampleKeys = dotenvKeys (c.dir + "/secrets.example.env");
        fixtureKeys = jsonKeys (../fixtures/stacks + "/${c.stack}.sops.json");
        builtKeys = builtKeys c.dir;
        # env.<part>.nix beside the compose: each renders its own
        # /run/stack-env/<stack>.<part>.env (nixos/modules/stack-env.nix).
        envParts = map (f: builtins.head (builtins.match "env\\.([a-z0-9-]+)\\.nix" f)) (
          lib.attrNames (
            lib.filterAttrs (
              f: t: t == "regular" && builtins.match "env\\.([a-z0-9-]+)\\.nix" f != null
            ) (builtins.readDir c.dir)
          )
        );
      }) composeFiles
    )
  );

  # The ONE enumeration of /mnt bind mounts: the same generator that writes
  # nixos/stack-dirs.nix also answers "which directories does which stack
  # need" for the lints below (finding #51). authentik is dropped — it runs on
  # the VPS, whose filesystems are not this host's.
  stackDirsGenerator = "${repo + "/nixos/generate-stack-dirs.py"}";
  stackDirsManifest = pkgs.writeText "stack-dirs-manifest.json" (
    builtins.toJSON (
      map (c: { inherit (c) stack; path = "${c.path}"; }) (
        lib.filter (c: c.stack != "authentik") composeFiles
      )
    )
  );
  # Emits {sources, directories, byStack}. `sources` is what a compose file
  # literally binds; `directories` adds the parents, which need rules of their
  # own (tmpfiles creates a missing parent with default ownership).
  stackDirsJson = "${py} ${stackDirsGenerator} --manifest ${stackDirsManifest} --json";

  # Every `ports:` regex below anchors on `$`, so a trailing `# todo` would
  # make a 0.0.0.0 publish invisible to three lints at once. Strip it first.
  pyNoComment = ''
    def nocomment(line):
        # YAML: '#' opens a comment at line start or after whitespace.
        return re.sub(r"(?:(?<=\s)|^)#.*$", "", line)
  '';

  # Handle blocks of a Caddyfile: matcher -> {host, ports, protected}. Three
  # lints read the same file and must not disagree about what it says. Nested
  # handles are attributed to the outermost (vaultwarden splits /admin off),
  # and `ports` keeps source order because auth-column-parity wants the last.
  pyCaddyHandles = ''
    def caddy_handles(path):
        matchers, handles = {}, {}
        current, current_depth, depth = None, 0, 0
        for raw in open(path):
            # Comments first: the header documents `import protected` in prose
            # and sample blocks, which must not count as routes.
            line = re.sub(r"#.*$", "", raw)
            m = re.match(r"\s*@(\S+)\s+host\s+(\S+)", line)
            if m:
                matchers[m.group(1)] = m.group(2)
            h = re.match(r"\s*handle\s+@(\S+)\s*\{", line)
            if h and current is None:
                current, current_depth = h.group(1), depth
                handles.setdefault(
                    current, {"host": None, "ports": [], "protected": False})
            if current is not None:
                r = handles[current]
                r["host"] = matchers.get(current)
                if re.match(r"\s*import\s+protected\s*$", line):
                    r["protected"] = True
                p = re.search(r"\breverse_proxy\s+localhost:(\d+)", line)
                if p:
                    r["ports"].append(int(p.group(1)))
            depth += line.count("{") - line.count("}")
            if current is not None and depth <= current_depth:
                current = None
        return handles
  '';

  mkLintDrv =
    name: attrs: script:
    runCommand "lint-${name}" attrs ''
      set -eu
      ${script}
      touch $out
    '';

  mkLint = name: mkLintDrv name { nativeBuildInputs = [ pkgs.python3 ]; };
in
{
  # Lints

  # Each native-OIDC consumer vs its Authentik blueprint. matching_mode is
  # strict, so drift is a silent login-time failure. One leg PER PAIR: nothing
  # here generalises to a provider that has not been added by hand.
  oidc-contract =
    mkLint "oidc-contract" # bash
      ''
        ${py} - <<'PY'
        import glob, json, os, re, sys, yaml

        server_url = ${builtins.toJSON vpsConfig.services.headscale.settings.server_url}
        client_id  = ${builtins.toJSON vpsConfig.services.headscale.settings.oidc.client_id}
        issuer     = ${builtins.toJSON vpsConfig.services.headscale.settings.oidc.issuer}

        with open("${(repo + "/headscale-vps/authentik/blueprints/custom/headscale-oidc.yaml")}") as f:
            # authentik's !Find / !KeyOf / !Env tags are irrelevant here, so
            # resolve every unknown tag to None rather than failing to parse.
            class Loose(yaml.SafeLoader):
                pass
            Loose.add_multi_constructor("!", lambda loader, suffix, node: None)
            doc = yaml.load(f, Loose)

        errs = []

        prov = next((e for e in doc["entries"]
                     if e["model"].endswith("oauth2provider")), None)
        if prov is None:
            errs.append("no oauth2provider entry in the blueprint")
        else:
            attrs = prov["attrs"]

            if attrs["client_id"] != client_id:
                errs.append(
                    f"client_id mismatch: headscale.nix has {client_id!r}, "
                    f"blueprint has {attrs['client_id']!r}")

            expected_redirect = server_url.rstrip("/") + "/oidc/callback"
            uris = [u["url"] for u in attrs["redirect_uris"]]
            if expected_redirect not in uris:
                errs.append(
                    f"redirect_uri mismatch: server_url {server_url!r} implies "
                    f"{expected_redirect!r}, blueprint offers {uris!r}")

            modes = {u.get("matching_mode") for u in attrs["redirect_uris"]}
            if modes == {"strict"} and expected_redirect not in uris:
                errs.append("matching_mode is strict, so the above is fatal at login")

        app = next((e for e in doc["entries"]
                    if e["model"] == "authentik_core.application"), None)
        if app is None:
            errs.append("no application entry in the blueprint")
        else:
            slug = app["identifiers"]["slug"]
            # Headscale's issuer must point at this application's OIDC path.
            if f"/application/o/{slug}/" not in issuer:
                errs.append(
                    f"issuer {issuer!r} does not reference the blueprint's "
                    f"application slug {slug!r}")

        # --- Immich: immich.json.template <-> immich-oidc.yaml -------------
        # immich-config-init renders the template verbatim (only the secret
        # substituted), so its oauth block is what the server will present.
        with open("${(repo + "/stacks/immich/immich.json.template")}") as f:
            tmpl = json.load(f)
        with open("${(repo + "/headscale-vps/authentik/blueprints/custom/immich-oidc.yaml")}") as f:
            idoc = yaml.load(f, Loose)

        oauth = tmpl.get("oauth") or {}
        external = (tmpl.get("server") or {}).get("externalDomain", "").rstrip("/")

        iprov = next((e for e in idoc["entries"]
                      if e["model"].endswith("oauth2provider")), None)
        if iprov is None:
            errs.append("immich: no oauth2provider entry in immich-oidc.yaml")
        else:
            iattrs = iprov["attrs"]
            if iattrs["client_id"] != oauth.get("clientId"):
                errs.append(
                    f"immich: client_id mismatch: template has "
                    f"{oauth.get('clientId')!r}, blueprint has "
                    f"{iattrs['client_id']!r}")

            uris = [u["url"] for u in iattrs["redirect_uris"]]
            # Web login and the user-settings link flow derive from
            # externalDomain; the mobile custom scheme is fixed.
            expected = [external + "/auth/login",
                        external + "/user-settings",
                        "app.immich:///oauth-callback"]
            for uri in expected:
                if uri not in uris:
                    errs.append(
                        f"immich: template externalDomain {external!r} "
                        f"implies redirect_uri {uri!r}, blueprint offers "
                        f"{uris!r}")

        iapp = next((e for e in idoc["entries"]
                     if e["model"] == "authentik_core.application"), None)
        if iapp is None:
            errs.append("immich: no application entry in immich-oidc.yaml")
        else:
            islug = iapp["identifiers"]["slug"]
            if f"/application/o/{islug}/" not in oauth.get("issuerUrl", ""):
                errs.append(
                    f"immich: issuerUrl {oauth.get('issuerUrl')!r} does not "
                    f"reference the blueprint's application slug {islug!r}")

        # --- Outline: stacks/outline/compose.yaml <-> outline-oidc.yaml ----
        # Outline has NO local accounts, so this pair IS the login. It builds
        # its callback as <URL>/auth/oidc.callback (image's
        # plugins/oidc/server/auth/oidcRouter.js).
        with open("${(repo + "/stacks/outline/compose.yaml")}") as f:
            ocomp = yaml.safe_load(f)
        oenv = {}
        for e in ((ocomp.get("services") or {}).get("outline") or {}).get(
                "environment") or []:
            k, _, v = str(e).partition("=")
            oenv[k] = v

        with open("${(repo + "/headscale-vps/authentik/blueprints/custom/outline-oidc.yaml")}") as f:
            odoc = yaml.load(f, Loose)

        oprov = next((e for e in odoc["entries"]
                      if e["model"].endswith("oauth2provider")), None)
        if oprov is None:
            errs.append("outline: no oauth2provider entry in outline-oidc.yaml")
        else:
            oattrs = oprov["attrs"]
            if oattrs["client_id"] != oenv.get("OIDC_CLIENT_ID"):
                errs.append(
                    f"outline: client_id mismatch: compose has "
                    f"{oenv.get('OIDC_CLIENT_ID')!r}, blueprint has "
                    f"{oattrs['client_id']!r}")
            expected = oenv.get("URL", "").rstrip("/") + "/auth/oidc.callback"
            ouris = [u["url"] for u in oattrs["redirect_uris"]]
            if expected not in ouris:
                errs.append(
                    f"outline: URL {oenv.get('URL')!r} implies redirect_uri "
                    f"{expected!r}, blueprint offers {ouris!r} — strict "
                    f"matching, so this is fatal at login")

        oapp = next((e for e in odoc["entries"]
                     if e["model"] == "authentik_core.application"), None)
        if oapp is None:
            errs.append("outline: no application entry in outline-oidc.yaml")
        else:
            oslug = oapp["identifiers"]["slug"]
            # Only the per-application endpoints carry the slug, so a rename
            # that misses OIDC_LOGOUT_URI leaves logout pointing at a 404.
            if f"/application/o/{oslug}/" not in oenv.get("OIDC_LOGOUT_URI", ""):
                errs.append(
                    f"outline: OIDC_LOGOUT_URI "
                    f"{oenv.get('OIDC_LOGOUT_URI')!r} does not reference the "
                    f"blueprint's application slug {oslug!r}")

        # --- Grist and Penpot: compose env <-> <app>-oidc.yaml --------------
        # OIDC is the only login of both. Each builds its redirect URI from
        # its public URL: Grist APP_HOME_URL + /oauth2/callback (OIDCConfig),
        # Penpot PENPOT_PUBLIC_URI + /api/auth/oidc/callback (auth/oidc.clj).
        # (stack, compose file, service, client-id key, public-URL key,
        #  callback path, key that must carry the application slug)
        for stack, cpath, svc, id_key, url_key, cb, slug_key in [
            ("grist", "${(repo + "/stacks/grist/compose.yaml")}", "grist",
             "GRIST_OIDC_IDP_CLIENT_ID", "APP_HOME_URL", "/oauth2/callback",
             "GRIST_OIDC_IDP_ISSUER"),
            ("penpot", "${(repo + "/stacks/penpot/compose.yaml")}", "penpot-backend",
             "PENPOT_OIDC_CLIENT_ID", "PENPOT_PUBLIC_URI", "/api/auth/oidc/callback",
             "PENPOT_OIDC_BASE_URI"),
        ]:
            with open(cpath) as f:
                raw = ((yaml.safe_load(f).get("services") or {}).get(svc) or {}).get(
                    "environment") or {}
            senv = ({str(k): str(v) for k, v in raw.items()} if isinstance(raw, dict)
                    else dict(str(e).partition("=")[::2] for e in raw))
            with open(f"${(repo + "/headscale-vps/authentik/blueprints/custom")}/{stack}-oidc.yaml") as f:
                sdoc = yaml.load(f, Loose)
            sprov = next((e for e in sdoc["entries"]
                          if str(e.get("model", "")).endswith("oauth2provider")), None)
            sapp = next((e for e in sdoc["entries"]
                         if e.get("model") == "authentik_core.application"), None)
            if sprov is None or sapp is None:
                errs.append(f"{stack}: {stack}-oidc.yaml needs an oauth2provider "
                            f"and an application entry")
                continue
            if sprov["attrs"]["client_id"] != senv.get(id_key):
                errs.append(
                    f"{stack}: client_id mismatch: compose {id_key} is "
                    f"{senv.get(id_key)!r}, blueprint has "
                    f"{sprov['attrs']['client_id']!r}")
            expected = senv.get(url_key, "").rstrip("/") + cb
            suris = [u["url"] for u in sprov["attrs"]["redirect_uris"]]
            if expected not in suris:
                errs.append(
                    f"{stack}: {url_key} {senv.get(url_key)!r} implies "
                    f"redirect_uri {expected!r}, blueprint offers {suris!r} — "
                    f"strict matching, so this is fatal at login")
            sslug = sapp["identifiers"]["slug"]
            if f"/application/o/{sslug}/" not in senv.get(slug_key, ""):
                errs.append(
                    f"{stack}: {slug_key} {senv.get(slug_key)!r} does not "
                    f"reference the blueprint's application slug {sslug!r}")

        # Jellyfin has no OIDC: jellyfin-oidc.yaml only marks the retired
        # provider and application absent (state: absent, identifiers only).
        with open("${(repo + "/headscale-vps/authentik/blueprints/custom/jellyfin-oidc.yaml")}") as f:
            jdoc = yaml.load(f, Loose)
        for e in jdoc["entries"]:
            if e.get("state") != "absent" or e.get("attrs"):
                errs.append(
                    f"jellyfin-oidc.yaml: {e['model']} must be state: absent "
                    f"with identifiers only — Jellyfin keeps its own logins")

        # --- !Env links: blueprint <-> worker env <-> sops template ---------
        # Loose resolves !Env to None, so the structural checks above are
        # blind to the one tag whose argument is a contract with two other
        # files. Scan the raw text of EVERY custom blueprint instead.
        with open("${(repo + "/headscale-vps/authentik/compose.yaml")}") as f:
            compose_doc = yaml.safe_load(f)
        worker_env = ((compose_doc.get("services") or {})
                      .get("worker") or {}).get("environment") or {}
        # compose allows mapping or "KEY=value" list form.
        if isinstance(worker_env, list):
            worker_env = {e.split("=", 1)[0] for e in worker_env}
        else:
            worker_env = set(worker_env)

        with open("${(repo + "/headscale-vps/modules/authentik.nix")}") as f:
            module_src = f.read()

        for bp in sorted(glob.glob(
                "${(repo + "/headscale-vps/authentik/blueprints/custom")}/*.yaml")):
            base = os.path.basename(bp)
            with open(bp) as f:
                # The blueprints DISCUSS !Env in comments; strip comment tails
                # so only real tag usage is captured.
                raw = "\n".join(
                    re.sub(r"(^|\s)#.*$", "", line) for line in f)
            # Only the scalar form is parsed, so fail loudly on the list form
            # rather than silently not checking it.
            if re.search(r"!Env\s*\[", raw):
                errs.append(
                    f"{base}: uses the list form '!Env [...]', which this "
                    f"lint does not parse — extend the scan before using it")
            for name in re.findall(r"!Env\s+(\w+)", raw):
                if name not in worker_env:
                    errs.append(
                        f"{base}: reads !Env {name}, but the worker "
                        f"environment in authentik/compose.yaml never sets "
                        f"it — the blueprint applies against an unset "
                        f"variable, the provider row stores an empty "
                        f"secret, and login fails at token exchange, "
                        f"silently")
                # sops-nix renders placeholders to sentinels before eval can
                # see them, so the template is only checkable as source text.
                # Word boundary: placeholder.FOO must not satisfy FOO_V2.
                if not re.search(
                        rf"placeholder\.{re.escape(name)}\b", module_src):
                    errs.append(
                        f"{base}: reads !Env {name}, but modules/"
                        f"authentik.nix's sops template never renders it — "
                        f"the compose :?-guard on the variable aborts "
                        f"authentik.service at boot, taking the whole IdP "
                        f"down")

        # Provider names are unique across ALL provider types (a proxy
        # provider is an OAuth2 provider underneath), and an application holds
        # one provider. A second present entry with the same provider name or
        # application slug fails or re-points the first — and Authentik
        # reports that only in the worker log, after rolling the blueprint
        # back. Hence the `<app>-sso` names beside the forward-auth ones.
        seen_provider, seen_slug = {}, {}
        for bp in sorted(glob.glob(
                "${(repo + "/headscale-vps/authentik/blueprints/custom")}/*.yaml")):
            base = os.path.basename(bp)
            with open(bp) as f:
                doc = yaml.load(f, Loose) or {}
            for e in doc.get("entries") or []:
                if e.get("state") == "absent":
                    continue
                ident = e.get("identifiers") or {}
                model = str(e.get("model", ""))
                if (model.startswith("authentik_providers_")
                        and model.endswith("provider") and ident.get("name")):
                    key, seen = ident["name"], seen_provider
                elif model == "authentik_core.application" and ident.get("slug"):
                    key, seen = ident["slug"], seen_slug
                else:
                    continue
                if key in seen:
                    errs.append(
                        f"{base}: {model} {key!r} is also declared in "
                        f"{seen[key]} — provider names and application slugs "
                        f"must be unique across blueprints")
                else:
                    seen[key] = base

        if errs:
            print("OIDC contract violations:", file=sys.stderr)
            for e in errs:
                print("  - " + e, file=sys.stderr)
            sys.exit(1)
        print("OIDC contract OK")
        PY
      '';

  # DEPLOY-READINESS (see default.nix): every sops.secrets name must exist in
  # the real secrets.sops.yaml, and its .example and every fixture must carry
  # the same key SET (order is irrelevant — both sides are compared as sets).
  # sops-nix fails at ACTIVATION when one is missing; sops-yaml keys stay
  # plaintext, so all of this is checkable without the production key.
  sops-declared =
    let
      # sops.templates need no leg of their own: a placeholder that is not a
      # declared secret fails evaluation outright. Only secrets read from the
      # host's own yaml count here; the stack and shared JSON files are pinned
      # by stack-env-drift and the shared leg below (and sops-nix's build-time
      # validateSopsFiles checks every key exists).
      declared =
        cfg:
        lib.attrNames (
          lib.filterAttrs (_: s: s.sopsFile == cfg.sops.defaultSopsFile) cfg.sops.secrets
        );

      # The desktop flake tracks nixos-unstable and pulls home-manager, so the
      # harness cannot evaluate it the way it does the two servers. Both of its
      # generated secret families come from modules that are pure functions of
      # `lib`, so the names still come from the config's own source rather than
      # from a second list here.
      desktopDeclared =
        map (n: "ssh/${n}") (lib.attrNames (import (repo + "/nixos-de/ssh-identities.nix")))
        ++ lib.attrNames
          (import (repo + "/nixos-de/modules/nixos/work-vpn.nix") { inherit lib; }).sops.secrets;

      # secrets/shared.sops.json, read by both hosts: the real key set and the
      # fixture's must agree, or a suite renders an env the host cannot.
      shared = {
        real = jsonKeys (repo + "/secrets/shared.sops.json");
        fixture = jsonKeys ../fixtures/shared.sops.json;
        example = dotenvKeys (repo + "/secrets/shared.example.env");
      };
    in
    mkLint "sops-declared" ''
      ${py} - <<'PY'
      import json, sys, yaml

      def keys(path):
          with open(path) as f:
              doc = yaml.safe_load(f)
          if not isinstance(doc, dict):
              print(f"{path}: not a yaml mapping", file=sys.stderr)
              sys.exit(1)
          # sops-nix addresses a nested value as "a/b", which is what the
          # desktop's ssh/<name> and workvpn/<param> declarations use — so
          # flatten to that shape rather than reading only the top level.
          # 'sops' is the metadata block sops appends on encryption.
          out = set()
          def walk(prefix, node):
              for k, v in node.items():
                  if not prefix and k == "sops":
                      continue
                  name = f"{prefix}/{k}" if prefix else k
                  walk(name, v) if isinstance(v, dict) else out.add(name)
          walk("", doc)
          return out

      # (host, real file, [(label, parity file)], names declared in Nix)
      cases = [
          ("headscale-vps",
           "${(repo + "/headscale-vps/secrets.sops.yaml")}",
           [("example", "${(repo + "/headscale-vps/secrets.sops.yaml.example")}"),
            ("test fixture", "${../fixtures/vps.sops.yaml}"),
            # The rotation suite's second-generation file. It was a stale
            # SUBSET once, which makes `rotation` prove less than it reads.
            ("rotation fixture", "${../fixtures/vps-rotated.sops.yaml}")],
           ${builtins.toJSON (declared vpsConfig)}),
          ("nixos",
           "${(repo + "/nixos/secrets.sops.yaml")}",
           [("example", "${(repo + "/nixos/secrets.sops.yaml.example")}"),
            ("test fixture", "${../fixtures/services-vm.sops.yaml}")],
           ${builtins.toJSON (declared servicesConfig)}),
          ("nixos-de",
           "${(repo + "/nixos-de/secrets.sops.yaml")}",
           [("example", "${(repo + "/nixos-de/secrets.sops.yaml.example")}")],
           ${builtins.toJSON desktopDeclared}),
      ]

      errs = []
      for host, real, parity, needed in cases:
          real_keys = keys(real)

          missing = sorted(set(needed) - real_keys)
          if missing:
              errs.append(f"{host}: declared in Nix but absent from the real "
                          f"secrets.sops.yaml (activation will fail): {missing}")

          for label, path in parity:
              other = keys(path)
              if other != real_keys:
                  errs.append(f"{host}: {label} drifted from secrets.sops.yaml "
                              f"(extra: {sorted(other - real_keys)}, "
                              f"missing: {sorted(real_keys - other)})")

      shared = json.loads(${builtins.toJSON (builtins.toJSON shared)})
      if shared["real"] is None:
          errs.append("secrets/shared.sops.json does not exist — run "
                      "secrets-gen/migrate-to-templates")
      else:
          for label, other in [("tests/fixtures/shared.sops.json", shared["fixture"]),
                               ("secrets/shared.example.env", shared["example"])]:
              other = set(other or [])
              if set(shared["real"]) != other:
                  errs.append(f"{label} drifted from secrets/shared.sops.json "
                              f"(extra: {sorted(other - set(shared['real']))}, "
                              f"missing: {sorted(set(shared['real']) - other)})")

      if errs:
          print("SOPS declaration problems:", file=sys.stderr)
          for e in errs:
              print("  - " + e, file=sys.stderr)
          sys.exit(1)
      print(f"SOPS declarations OK ({len(cases)} hosts, "
            f"{sum(len(c[2]) for c in cases)} parity files, "
            f"{len(shared['real'] or [])} shared keys)")
      PY
    '';

  # finding #2: sops-install-secrets treats dotenv exactly like binary — the
  # per-secret key is never applied, so every /run/secrets/<name> would hold
  # the WHOLE decrypted document. OS-level secrets must therefore be yaml.
  sops-dotenv-extraction =
    let
      offenders =
        host: cfg:
        let
          fmt = cfg.sops.defaultSopsFormat;
          perKey = lib.attrNames (lib.filterAttrs (_: s: s.key != "") cfg.sops.secrets);
          usesTemplates = cfg.sops.templates != { };
        in
        lib.optional (fmt == "dotenv" && (perKey != [ ] || usesTemplates)) {
          inherit host;
          format = fmt;
          secrets = perKey;
          templates = lib.attrNames cfg.sops.templates;
        };
      bad = offenders "headscale-vps" vpsConfig ++ offenders "nixos" servicesConfig;
    in
    mkLint "sops-dotenv-extraction" ''
      ${py} - <<'PY'
      import json, sys
      bad = json.loads(${builtins.toJSON (builtins.toJSON bad)})
      if bad:
          print("sops-nix will not extract per-key values from a dotenv file.",
                file=sys.stderr)
          print("sops-install-secrets treats dotenv like binary, so each of "
                "these secrets receives the WHOLE decrypted document:",
                file=sys.stderr)
          for b in bad:
              print(f"  {b['host']} (defaultSopsFormat = {b['format']!r})",
                    file=sys.stderr)
              for s in b["secrets"]:
                  print(f"    secret   {s}", file=sys.stderr)
              for t in b["templates"]:
                  print(f"    template {t}  (placeholders get the whole file)",
                        file=sys.stderr)
          print("", file=sys.stderr)
          print("Fix: move these into a .sops.yaml with "
                "defaultSopsFormat = \"yaml\" (stack secrets are JSON, "
                "rendered by nixos/modules/stack-env.nix).",
                file=sys.stderr)
          sys.exit(1)
      print("sops dotenv extraction OK")
      PY
    '';

  # Every compose `image:` is pinned in lib/images.nix, resolves in its
  # registry, and no pin outlives its reference. A tag that does not exist
  # cannot be pulled on the real host either — three already shipped.
  image-pins =
    mkLint "image-pins" ''
      ${py} - <<'PY'
      import json, re, sys

      manifest = json.load(open("${manifest}"))
      pinned   = json.loads(${builtins.toJSON (builtins.toJSON (removeAttrs images [ "_unresolved" "_skipped" ]))})
      unresolved = json.loads(${builtins.toJSON (builtins.toJSON images._unresolved or [ ])})
      skipped    = json.loads(${builtins.toJSON (builtins.toJSON images._skipped or [ ])})

      errs = []
      if unresolved:
          errs.append("image references that do not exist in their registry "
                      "(deploy-blocking): " + ", ".join(unresolved))

      refs = set()
      for c in manifest:
          for line in open(c["path"]):
              m = re.match(r"\s*image:\s*(\S+)", line)
              if m:
                  refs.add(m.group(1))

      pinned_refs = {v["composeRef"] for v in pinned.values()}
      missing = sorted(refs - pinned_refs - set(skipped) - set(unresolved))
      if missing:
          errs.append("compose references with no pin in tests/lib/images.nix "
                      "(run tests/update-images.sh): " + ", ".join(missing))

      stale = sorted(pinned_refs - refs)
      if stale:
          errs.append("pins for images no longer referenced by any compose "
                      "file: " + ", ".join(stale))

      if errs:
          print("Image pin problems:", file=sys.stderr)
          for e in errs:
              print("  - " + e, file=sys.stderr)
          sys.exit(1)
      print(f"Image pins OK ({len(pinned_refs)} pinned, {len(skipped)} skipped)")
      PY
    '';

  # A stack's env exists only where stack-env.nix renders one — the stack has a
  # secrets.sops.json — and only at /run/stack-env/<stack>.env, plus one
  # /run/stack-env/<stack>.<part>.env per env.<part>.nix beside the compose, so
  # a compose naming any other env_file never starts on the host.
  env-file-coverage =
    mkLint "env-file-coverage" ''
      ${py} - <<'PY'
      import json, sys, yaml

      manifest = json.load(open("${manifest}"))
      errs, warns = [], []

      def env_files(compose):
          for svc in ((compose or {}).get("services") or {}).values():
              ef = (svc or {}).get("env_file")
              for e in ([ef] if isinstance(ef, (str, dict)) else (ef or [])):
                  yield e["path"] if isinstance(e, dict) else e

      for c in manifest:
          refs = list(env_files(yaml.safe_load(open(c["path"]))))
          has_env = c["fixtureKeys"] is not None or c["hasSecrets"]
          if not refs:
              if has_env and c["stack"] != "authentik":
                  warns.append(f"{c['stack']}: secrets are rendered but no "
                               f"service reads them (no env_file)")
              continue
          want = f"/run/stack-env/{c['stack']}.env"
          parts = {f"/run/stack-env/{c['stack']}.{p}.env" for p in c["envParts"]}
          # Another stack's part named for this one (stacks/<other>/env.<this>.nix):
          # its secrets stay stored once, in the other stack's file.
          consumed = {f"/run/stack-env/{o['stack']}.{c['stack']}.env"
                      for o in manifest if c["stack"] in o["envParts"]}
          for r in refs:
              if r.strip() != want and r.strip() not in parts and r.strip() not in consumed:
                  errs.append(f"{c['stack']}: env_file is {r.strip()!r}; it must "
                              f"be {want}, a <stack>.<part>.env from an "
                              f"env.<part>.nix, or <other>.{c['stack']}.env from "
                              f"stacks/<other>/env.{c['stack']}.nix — the files "
                              f"stack-env-publish writes")
          own = [r for r in refs if r.strip() not in consumed]
          if own and c["fixtureKeys"] is None:
              errs.append(f"{c['stack']}: env_file but no "
                          f"tests/fixtures/stacks/{c['stack']}.sops.json — the "
                          f"suites cannot render this stack's env")
          if own and not c["hasSecrets"]:
              warns.append(f"{c['stack']}: env_file but no secrets.sops.json "
                           f"yet — run secrets-gen/migrate-to-templates")

      for w in warns:
          print("WARN: " + w)
      if errs:
          print("env_file coverage problems:", file=sys.stderr)
          for e in errs:
              print("  - " + e, file=sys.stderr)
          sys.exit(1)
      print("env_file coverage OK")
      PY
    '';

  # Caddy is the only path in on both hosts: a route to a port nothing
  # publishes is a 502 with no other symptom.
  caddy-routes =
    mkLint "caddy-routes" ''
      ${py} - <<'PY'
      import json, re, sys

      ${pyNoComment}
      manifest = json.load(open("${manifest}"))
      caddyfile = open("${(repo + "/stacks/caddy/Caddyfile")}").read()
      # Comments stripped: the file documents a sample reverse_proxy that would
      # otherwise report as a route to a service nobody deployed.
      caddyfile = "\n".join(re.sub(r"#.*$", "", l) for l in caddyfile.splitlines())

      # Ports published by any services-VM stack, as host-side port numbers.
      published = {}
      for c in manifest:
          if c["stack"] == "authentik":
              continue  # VPS host, fronted by its own Caddy
          for line in map(nocomment, open(c["path"])):
              # The /tcp|/udp suffix is optional: without it in the regex, a
              # suffixed publish drops out of `published` and its route
              # reports as a phantom 502.
              m = re.search(
                  r"^\s*-\s*['\"]?(?:127\.0\.0\.1:)?(\d+):(\d+)(?:/(?:tcp|udp))?['\"]?\s*$",
                  line)
              if m:
                  published[m.group(1)] = c["stack"]

      routed = set(re.findall(r"reverse_proxy\s+localhost:(\d+)", caddyfile))

      # 🚨 A `network_mode: host` service has NO ports: entry, so it is absent
      # from `published` and looks like a phantom 502. Where it binds is
      # decided by its own config, which this lint does not read — so it is
      # declared here, port -> (stack, reason), and checked against reality
      # below rather than taken on trust.
      HOST_NETWORK_ROUTED = {
          "10450": ("gatus",
                    "network_mode: host with no ports: entry. It binds itself "
                    "down with web.address 127.0.0.1 / web.port 10450 in "
                    "gatus.yaml, which gives the same exposure a loopback "
                    "publish would — and tests/suites/gatus.nix proves that "
                    "from another machine, because no static check can."),
      }

      errs = []

      # A declaration is only honoured if the stack really is host-networked;
      # otherwise this table becomes a way to excuse an ordinary missing
      # publish, the failure it exists to report.
      host_net_stacks = set()
      for c in manifest:
          for line in map(nocomment, open(c["path"])):
              if re.match(r"\s*network_mode:\s*host\s*$", line):
                  host_net_stacks.add(c["stack"])
      for port, (stack, _reason) in HOST_NETWORK_ROUTED.items():
          if stack not in host_net_stacks:
              errs.append(f"HOST_NETWORK_ROUTED claims {port} belongs to "
                          f"host-networked stack {stack!r}, but no service in "
                          f"that stack sets network_mode: host any more. "
                          f"Remove the entry — a stale one silently excuses "
                          f"whatever takes that port next")
          elif port not in routed:
              errs.append(f"HOST_NETWORK_ROUTED lists {port}, which the "
                          f"Caddyfile no longer routes. Remove the entry")

      for port in sorted(routed - set(published) - set(HOST_NETWORK_ROUTED)):
          errs.append(f"Caddyfile reverse_proxies localhost:{port}, which no "
                      f"compose file publishes -> 502")

      unrouted = sorted(set(published) - routed)
      for port in unrouted:
          print(f"NOTE: {published[port]} publishes {port} with no Caddy route "
                f"(unreachable, may be intentional)")

      if errs:
          print("Caddy routing problems:", file=sys.stderr)
          for e in errs:
              print("  - " + e, file=sys.stderr)
          sys.exit(1)
      print(f"Caddy routes OK ({len(routed)} routes, "
            f"{len(HOST_NETWORK_ROUTED)} host-networked)")
      PY
    '';

  # A route that imports `protected` for a host forward-auth.yaml does not
  # know is a production LOCKOUT, not a login page: the outpost routes by
  # X-Forwarded-Host and matches nothing. Same for a proxyprovider missing
  # from the outpost's `providers:` — that list REPLACES on apply.
  forward-auth-coverage =
    mkLint "forward-auth-coverage" ''
      ${py} - <<'PY'
      import re, sys, yaml

      ${pyCaddyHandles}
      handles = caddy_handles("${(repo + "/stacks/caddy/Caddyfile")}")
      protected = {n: r["host"] for n, r in handles.items() if r["protected"]}

      errs = []
      for name, host in sorted(protected.items()):
          if host is None:
              errs.append(f"handle @{name} imports protected but no "
                          f"'@{name} host ...' matcher was found — cannot "
                          f"verify its blueprint coverage")
      caddy_hosts = {h for h in protected.values() if h}

      # Parser-rot sentinel: the bentopdf pilot is permanently protected, so a
      # parse without it is a false green on every lockout this lint catches.
      assert "bentopdf.svc.idanreed.com" in caddy_hosts, (
          f"forward-auth-coverage parser found {sorted(caddy_hosts)} but not "
          "the bentopdf pilot — the Caddyfile parser has rotted; fix it "
          "before trusting this lint"
      )

      # --- Blueprint: external_host per provider, outpost assignment -------
      with open("${(repo + "/headscale-vps/authentik/blueprints/custom/forward-auth.yaml")}") as f:
          # Unlike oidc-contract, !KeyOf's scalar (the provider id) is needed
          # to check the outpost list, so unknown tags keep their scalar.
          class Loose(yaml.SafeLoader):
              pass
          def keep_scalar(loader, suffix, node):
              if isinstance(node, yaml.ScalarNode):
                  return loader.construct_scalar(node)
              return None
          Loose.add_multi_constructor("!", keep_scalar)
          doc = yaml.load(f, Loose)

      provider_hosts = {}   # bare hostname -> provider entry id
      provider_ids = set()
      outpost_providers = None
      for e in doc.get("entries", []):
          model = e.get("model", "")
          if model == "authentik_providers_proxy.proxyprovider":
              provider_ids.add(e.get("id"))
              eh = (e.get("attrs") or {}).get("external_host", "")
              host = re.sub(r"^https?://", "", eh).rstrip("/")
              if host:
                  provider_hosts[host] = e.get("id")
          elif model == "authentik_outposts.outpost":
              outpost_providers = ((e.get("attrs") or {}).get("providers")) or []

      for host in sorted(caddy_hosts - set(provider_hosts)):
          errs.append(
              f"Caddyfile imports (protected) for {host} but "
              f"forward-auth.yaml has no proxyprovider with that "
              f"external_host — the outpost cannot match the forwarded Host, "
              f"so on the next caddy-stack sync EVERY request to {host} 404s "
              f"or redirect-loops (production lockout). Add the blueprint "
              f"entry AND deploy the VPS before the route goes live.")

      if outpost_providers is None:
          errs.append("forward-auth.yaml has no authentik_outposts.outpost "
                      "entry — no provider is assigned anywhere")
      else:
          for pid in sorted(provider_ids - set(outpost_providers)):
              errs.append(
                  f"provider entry {pid!r} is not in the embedded outpost's "
                  f"providers list — that list REPLACES on apply, so this "
                  f"provider is unassigned and its host locks out exactly "
                  f"like a missing entry")

      # --- Warn-only: overview FwdAuth rows not yet behind protected -------
      overview = open("${overviewMd}").read()
      norm = lambda s: re.sub(r"[^a-z0-9]", "", s.lower())
      protected_labels = {norm(h.split(".")[0]) for h in caddy_hosts}
      for line in overview.splitlines():
          cells = [c.strip() for c in line.strip().strip("|").split("|")]
          if len(cells) >= 5 and cells[3].strip("* ") == "FwdAuth":
              if norm(cells[0]) not in protected_labels:
                  print(f"WARN: services.md row '{cells[0]}' is marked FwdAuth "
                        f"but no Caddy route imports protected for it yet "
                        f"(roadmap, not drift)")

      if errs:
          print("forward-auth coverage problems:", file=sys.stderr)
          for e in errs:
              print("  - " + e, file=sys.stderr)
          sys.exit(1)
      print(f"forward-auth coverage OK ({len(caddy_hosts)} protected hosts, "
            f"{len(provider_hosts)} blueprint hosts, all assigned)")
      PY
    '';

  # tailscale0 is a trusted interface, so binding 127.0.0.1 is the ONLY thing
  # keeping a stack off the tailnet. A bare "10100:8000" republishes to every
  # peer, bypassing Caddy and whatever forward auth sits in front of it.
  loopback-binding =
    mkLint "loopback-binding" ''
      ${py} - <<'PY'
      import json, re, sys

      ${pyNoComment}
      manifest = json.load(open("${manifest}"))
      errs = []

      # Named exemptions, for protocols whose peers must dial THIS host. Each
      # entry states why the publish grants nobody anything; an unused entry is
      # an ERROR, not dead weight — see the staleness loop below.
      EXEMPT = {
          ("notes-sync", "22000:22000/tcp"):
              "Syncthing BEP. Peers dial THIS host; a loopback publish makes "
              "the server undialable and leaves only the public relay pool, "
              "which needs egress and defeats the point. Safe because BEP is "
              "mutually authenticated by device certificate before anything "
              "else happens — every peer must be added by device ID and "
              "accepted on BOTH sides, so an unknown device is rejected at the "
              "TLS layer. Note 22000 IS LAN-reachable: docker DNATs in "
              "nat/PREROUTING, which the host firewall's INPUT-only filtering "
              "never sees. The device certificate is the only control in "
              "front of it.",
          ("notes-sync", "22000:22000/udp"):
              "Same as the tcp entry: BEP's QUIC transport.",
          ("media", "8096:8096"):
              "Jellyfin for LAN clients (TVs, phones at home) at the port its "
              "apps expect, without the tailnet. Grants nothing the Caddy "
              "route does not: that route has no forward auth (it would break "
              "every native client), so Jellyfin's own login (LDAP and the "
              "local admin) is the only control on both paths. LAN-reachable "
              "including the IoT VLAN (docker DNATs before INPUT), plain HTTP "
              "there.",
      }
      used = set()

      for c in manifest:
          for n, raw in enumerate(open(c["path"]), 1):
              line = nocomment(raw)
              # Long form puts host_ip on a DIFFERENT line, which a
              # line-oriented scan cannot check — so it is an error, not a
              # silent gap.
              if re.match(r"\s*-?\s*published:", line):
                  errs.append(f"{c['stack']} compose.yaml:{n}: long-form ports "
                              f"entry ('published:') — this line-based lint "
                              f"cannot verify its host_ip; use the short form "
                              f"'127.0.0.1:HOST:CONTAINER[/tcp|/udp]'")
                  continue
              # The /tcp|/udp suffix is optional: without it in the regex, a
              # suffixed publish escapes the loopback check entirely.
              m = re.search(
                  r"^\s*-\s*['\"]?([0-9.:]+):(\d+)(?:/(?:tcp|udp))?['\"]?\s*$",
                  line)
              if not m:
                  continue
              spec = m.group(0).strip().lstrip("- ").strip("'\"")
              parts = spec.split(":")
              key = (c["stack"], spec)
              if key in EXEMPT:
                  used.add(key)
                  continue
              if len(parts) == 2:
                  errs.append(f"{c['stack']} compose.yaml:{n}: '{spec}' binds "
                              f"0.0.0.0 — reachable from the whole tailnet, "
                              f"bypassing Caddy. Use 127.0.0.1:{parts[0]}:{parts[1]}")
              elif len(parts) == 3 and parts[0] != "127.0.0.1":
                  errs.append(f"{c['stack']} compose.yaml:{n}: '{spec}' binds "
                              f"{parts[0]} rather than 127.0.0.1")

      for key in sorted(EXEMPT.keys() - used):
          errs.append(f"stale loopback-binding exemption for {key[0]} "
                      f"'{key[1]}' — nothing publishes it any more. Remove the "
                      f"entry rather than leaving a standing permission that "
                      f"would silently cover the next stack to reuse the port.")

      if errs:
          print("Port binding problems:", file=sys.stderr)
          for e in errs:
              print("  - " + e, file=sys.stderr)
          sys.exit(1)
      print("Port bindings OK")
      PY
    '';

  # docs/services.md is the authoritative inventory, kept in sync BY HAND: every
  # published port needs a row, and a row that pins a tag must match the
  # compose. One-directional — a row without a stack is the roadmap.
  overview-sync =
    mkLint "overview-sync" ''
      ${py} - <<'PY'
      import json, re, sys

      ${pyNoComment}
      manifest = json.load(open("${manifest}"))
      overview = open("${overviewMd}").read()

      # Inventory rows: | Name | Volume | Port | Auth | Image | ...
      rows = []
      for line in overview.splitlines():
          cells = [c.strip() for c in line.strip().strip("|").split("|")]
          if len(cells) >= 5 and re.search(r"\d", cells[2] or ""):
              rows.append({"name": cells[0], "port": cells[2],
                           "image": cells[4].strip("`")})

      def row_ports(r):
          # "127.0.0.1:10000" and "10050-10057" style cells both appear.
          out = set()
          for m in re.finditer(r"(\d{4,5})", r["port"]):
              out.add(m.group(1))
          return out

      inv_ports = {}
      for r in rows:
          for p in row_ports(r):
              inv_ports.setdefault(p, []).append(r)

      errs = []
      for c in manifest:
          if c["stack"] == "authentik":
              continue  # VPS host: inventoried under its own section semantics
          text = open(c["path"]).read()
          # Comments stripped for the PORT scan only: the tag check below reads
          # raw text on purpose, so a pin named in a comment still counts.
          ports_text = "\n".join(map(nocomment, text.splitlines()))
          for m in re.finditer(
              r"^\s*-\s*['\"]?(?:127\.0\.0\.1:)?(\d{4,5}):\d+(?:/(?:tcp|udp))?['\"]?\s*$",
              ports_text, re.M):
              port = m.group(1)
              hits = inv_ports.get(port)
              if not hits:
                  errs.append(f"{c['stack']}: publishes {port} but "
                              f"docs/services.md has no row with that port")
                  continue
              # Tag agreement, when the row pins one.
              for r in hits:
                  if ":" in r["image"]:
                      if r["image"] not in text:
                          errs.append(
                              f"{c['stack']}: services.md row '{r['name']}' pins "
                              f"image {r['image']!r} but the compose file does "
                              f"not contain it")

      if errs:
          print("Inventory drift (docs/services.md vs compose):", file=sys.stderr)
          for e in errs:
              print("  - " + e, file=sys.stderr)
          sys.exit(1)
      print(f"Overview sync OK ({len(rows)} inventory rows checked)")
      PY
    '';

  # Three strings must agree or the authentik jail reads zero journal lines
  # FOREVER while fail2ban-client still lists it active: the compose journald
  # tag, the jail's journalmatch, and the filter file's. No suite sees it.
  fail2ban-journal-contract =
    mkLint "fail2ban-journal-contract" ''
      ${py} - <<'PY'
      import sys, yaml

      with open("${repo + "/headscale-vps/authentik/compose.yaml"}") as f:
          doc = yaml.safe_load(f)
      server = doc["services"]["server"]
      logging = server.get("logging") or {}

      errs = []
      if logging.get("driver") != "journald":
          errs.append("the server container's logging driver is "
                      f"{logging.get('driver')!r}, not journald — fail2ban's "
                      "systemd backend cannot see json-file logs")
      tag = (logging.get("options") or {}).get("tag")
      if not tag:
          errs.append("the server container's journald logging has no tag — "
                      "the jail's journalmatch has nothing to match")

      with open("${repo + "/headscale-vps/configuration.nix"}") as f:
          cfg = f.read()
      # Both consumers, exact forms: the jail setting (nix string) and the
      # filter file line (raw INI inside the etc text).
      if tag:
          want = f"CONTAINER_TAG={tag}"
          jail = f'journalmatch = "{want}"'
          filt = f"journalmatch = {want}"
          if jail not in cfg:
              errs.append(f"jail journalmatch does not pin {want!r} — the "
                          "jail watches a tag nothing emits")
          if filt not in cfg:
              errs.append(f"filter-file journalmatch does not pin {want!r}")

      if errs:
          print("fail2ban journal contract violations:", file=sys.stderr)
          for e in errs:
              print("  - " + e, file=sys.stderr)
          sys.exit(1)
      print(f"fail2ban journal contract OK (tag {tag!r}, jail + filter agree)")
      PY
    '';

  # The VPS ships its journal into the services VM's VictoriaLogs across six
  # couplings that nothing else links — sink host, sink path, _stream_fields,
  # token name, the token in both .example files, and the vhost NEVER gaining
  # `import protected`. Every drift is silent in both directions.
  vlogs-ingest-contract =
    mkLint "vlogs-ingest-contract" ''
      ${py} - <<'PY'
      import re, sys, yaml

      shipper = open("${repo + "/headscale-vps/modules/log-shipper.nix"}").read()
      caddyfile = open("${repo + "/stacks/caddy/Caddyfile"}").read()
      vmalloy = open("${repo + "/stacks/logging/config.alloy"}").read()

      errs = []

      # --- the collector's side -------------------------------------------
      host = re.search(r'ingestHost\s*=\s*"([^"]+)"', shipper)
      path = re.search(r'ingestPath\s*=\s*"([^"]+)"', shipper)
      fields = re.search(r'streamFields\s*=\s*"([^"]+)"', shipper)
      if not (host and path and fields):
          sys.exit("log-shipper.nix no longer defines ingestHost/ingestPath/"
                   "streamFields as plain string lets — this lint reads them "
                   "textually; fix the lint before trusting it")
      host, path, fields = host.group(1), path.group(1), fields.group(1)

      # The url must really be BUILT from those lets, or this lint is checking
      # three variables nothing uses.
      if 'url = "https://''${ingestHost}''${ingestPath}?_stream_fields=''${streamFields}"' not in shipper:
          errs.append("log-shipper.nix's sink url is no longer assembled from "
                      "ingestHost/ingestPath/streamFields over https — this "
                      "lint's other legs are then vacuous")

      # --- 3: stream fields match the other collector ----------------------
      other = re.search(r"_stream_fields=([A-Za-z0-9_,]+)", vmalloy)
      if not other:
          sys.exit("stacks/logging/config.alloy has no _stream_fields in its "
                   "sink url — fix this lint")
      if other.group(1) != fields:
          errs.append(f"_stream_fields drift: log-shipper.nix pushes "
                      f"{fields!r} but stacks/logging/config.alloy pushes "
                      f"{other.group(1)!r}. Two collectors defining different "
                      f"streams from the same labels makes every cross-host "
                      f"query quietly host-specific")

      # --- the caddy side: find the handle block for this vhost ------------
      lines = [re.sub(r"#.*$", "", l) for l in caddyfile.splitlines()]
      matcher = None
      for l in lines:
          m = re.match(r"\s*@(\S+)\s+host\s+" + re.escape(host) + r"\s*$", l)
          if m:
              matcher = m.group(1)
              break
      if matcher is None:
          errs.append(f"no Caddy vhost matcher for {host!r} — the collector "
                      f"pushes at a hostname nothing serves (every push fails "
                      f"TLS or 404s, and alloy just retries)")
          block = []
      else:
          block, depth, inside = [], 0, False
          for l in lines:
              if re.match(r"\s*handle\s+@" + re.escape(matcher) + r"\s*\{", l):
                  inside, depth = True, 0
              if inside:
                  block.append(l)
                  depth += l.count("{") - l.count("}")
                  if depth <= 0 and len(block) > 1:
                      break
      body = "\n".join(block)

      if block:
          # --- 2: only the push path is reachable --------------------------
          if f"not path {path}" not in body:
              errs.append(f"the {host} handle does not restrict to {path!r}. "
                          f"VictoriaLogs serves its /select/* query api and "
                          f"/internal/* maintenance endpoints on the SAME port "
                          f"as ingest and has no auth of its own, so the path "
                          f"allowlist IS the authorization model")
          if "respond @not_ingest" not in body:
              errs.append(f"the {host} handle has no `respond` rejecting "
                          f"non-ingest paths")

          # --- 4: the token gate ------------------------------------------
          if "Authorization" not in body or "{$VLOGS_INGEST_TOKEN}" not in body:
              errs.append(f"the {host} handle does not gate on an "
                          f"Authorization: Bearer {{$VLOGS_INGEST_TOKEN}} "
                          f"header — the fleet's log store would be writable "
                          f"by anything that reaches the tailnet")
          if "respond @unauthorized" not in body:
              errs.append(f"the {host} handle matches the token but never "
                          f"`respond`s to a mismatch — the matcher is inert")

          # --- 4b: the unset-token guard, and it must come FIRST ------------
          # The var is substituted at ADAPT time, so between a push and
          # `sopsgen apply` the check degrades to a literal "Bearer " — an
          # OPEN write endpoint (the live state on 2026-09-06). Caddy keeps
          # same-directive `respond`s in source order.
          if 'header Authorization "Bearer "' not in body:
              errs.append(f"the {host} handle has no unset-token guard. Add a "
                          f'@empty_token matcher on the literal "Bearer " '
                          f"responding 503 BEFORE the token check, or the "
                          f"vhost is wide open in the window between a push "
                          f"and `sopsgen apply`")
          elif body.index('header Authorization "Bearer "') > \
               body.index("{$VLOGS_INGEST_TOKEN}"):
              errs.append(f"the {host} unset-token guard is written AFTER the "
                          f"token check. Caddy keeps same-directive `respond`s "
                          f"in source order, so it never fires and the open "
                          f"window is back")

          # --- 6: never forward auth --------------------------------------
          if "import protected" in body:
              errs.append(f"the {host} handle imports `protected`. Forward "
                          f"auth answers an unauthenticated PUSH with a 302 to "
                          f"authentik; alloy treats that as a non-retryable "
                          f"success and the lines are GONE. Machine ingest "
                          f"authenticates with the bearer token, never with a "
                          f"browser redirect")

      # --- 5: ONE secret, read by both hosts -------------------------------
      # The shipper's token and Caddy's must be the same value, so both read
      # VLOGS_INGEST_TOKEN from secrets/shared.sops.json: the VPS through
      # secrets/shared.nix, Caddy through its env.nix. A host-local copy
      # anywhere would be generated independently and 401 forever.
      if "sops.secrets.VLOGS_INGEST_TOKEN" not in shipper:
          errs.append("log-shipper.nix does not declare "
                      "sops.secrets.VLOGS_INGEST_TOKEN — nothing delivers the "
                      "token to /run/secrets")
      caddy_env = open("${repo}/stacks/caddy/env.nix").read()
      if 'VLOGS_INGEST_TOKEN = shared "VLOGS_INGEST_TOKEN"' not in caddy_env:
          errs.append("stacks/caddy/env.nix does not build VLOGS_INGEST_TOKEN "
                      "from the shared file — an unset var makes the matcher "
                      'expect a bare "Bearer " (an OPEN ingest endpoint)')
      for f in ["headscale-vps/secrets.sops.yaml.example",
                "stacks/caddy/secrets.example.env"]:
          if "VLOGS_INGEST_TOKEN" in open("${repo}/" + f).read():
              errs.append(f"{f} still lists VLOGS_INGEST_TOKEN — the value "
                          f"lives only in secrets/shared.sops.json")

      if errs:
          print("vlogs ingest contract violations:", file=sys.stderr)
          for e in errs:
              print("  - " + e, file=sys.stderr)
          sys.exit(1)
      print(f"vlogs ingest contract OK ({host}{path}, _stream_fields={fields})")
      PY
    '';

  # findings #10 and #14, on servicesFullConfig — the ONE eval that includes
  # the real hardware config, since every VM suite replaces it with tmpfs
  # stubs: /srv/komodo exists 0700 root, no rule names the retired
  # /srv/stacks, and every /mnt bind source has a tmpfiles 'd' rule so docker
  # cannot create it root-owned.
  tmpfiles-ownership =
    mkLint "tmpfiles-ownership" ''
      ${stackDirsJson} > dirs.json
      ${py} - <<'PY'
      import json, sys

      rules = json.loads(${builtins.toJSON (builtins.toJSON servicesFullConfig.systemd.tmpfiles.rules)})

      # tmpfiles rule fields: type path mode user group age [argument]
      komodo = [r.split() for r in rules
                if len(r.split()) >= 5 and r.split()[1] == "/srv/komodo"]

      errs = []
      # Periphery's root: it clones every stack under stacks/<name>, and the
      # bind mount needs the source to exist before the container starts.
      if not any(f[0].lower().startswith("d") for f in komodo):
          errs.append("no tmpfiles 'd' rule creates /srv/komodo — Periphery's "
                      "clone root bind mount has no source on first boot")
      # Every clone's .git/config carries the komodo bot's token in its remote URL.
      if any(f[0].lower().startswith("d") and f[2] != "0700" for f in komodo):
          errs.append("/srv/komodo must be 0700 root: every clone's .git/config "
                      "holds the Forgejo bot token in its remote URL")
      if any(r.split()[1] == "/srv/stacks" for r in rules if len(r.split()) >= 2):
          errs.append("a tmpfiles rule still names /srv/stacks — nothing "
                      "delivers there any more (Komodo clones to /srv/komodo)")

      # --- bind-source parity ---------------------------------------------
      # Not redundant with stack-dirs-generated: that compares the generator's
      # output to the checked-in file, this measures the DEPLOYED config — so
      # it is what fails if hardware-configuration.nix stops importing
      # stack-dirs.nix, or something mkForces the rule list away.
      enum = json.load(open("dirs.json"))
      d_paths = {r.split()[1] for r in rules
                 if len(r.split()) >= 5 and r.split()[0].lower().startswith("d")}
      for path, stacks in sorted(enum["directories"].items()):
          if path not in d_paths:
              errs.append(f"{'/'.join(stacks)} needs {path}, which has no "
                          "tmpfiles 'd' rule in the evaluated services-VM "
                          "config — docker will create it root-owned on first "
                          "deploy. Run nixos/generate-stack-dirs.sh (and check "
                          "hardware-configuration.nix still imports "
                          "./stack-dirs.nix).")

      if errs:
          print("tmpfiles problems:", file=sys.stderr)
          for e in errs:
              print("  - " + e, file=sys.stderr)
          sys.exit(1)
      print("tmpfiles OK (/srv/komodo); "
            f"{len(enum['sources'])} bind sources across "
            f"{len(enum['byStack'])} stacks, {len(enum['directories'])} "
            "directories with them, all have 'd' rules")
      PY
    '';

  # finding #51: nixos/stack-dirs.nix is generated from the compose files and
  # checked in (a flake cannot reference ../stacks/), so regenerate and
  # byte-compare. Bytes, not rule-set equality — the prose explaining each
  # ownership is the load-bearing half and must not rot from its value.
  stack-dirs-generated =
    mkLint "stack-dirs-generated" ''
      ${py} ${stackDirsGenerator} --manifest ${stackDirsManifest} > generated.nix
      if ! diff -u ${repo + "/nixos/stack-dirs.nix"} generated.nix > diff.txt; then
        echo "nixos/stack-dirs.nix is not what the generator produces." >&2
        echo >&2
        sed -e 's/^/  /' diff.txt >&2
        echo >&2
        echo "Fix: run ./nixos/generate-stack-dirs.sh and commit the result." >&2
        echo "Do NOT hand-edit stack-dirs.nix; ownership and prose are decided" >&2
        echo "in nixos/generate-stack-dirs.py (DIR_NOTES / STACK_NOTES)." >&2
        exit 1
      fi
      echo "nixos/stack-dirs.nix matches the generator ($(grep -c '^    "d ' generated.nix) rules)"
    '';

  # The three key sets per stack (secrets.sops.json, its secrets.example.env,
  # the fixture) must agree, and none may store a key env.nix builds. A key the
  # real file lacks fails activation; a fixture-only key is a green suite and a
  # host that cannot render the env.
  stack-env-drift =
    mkLint "stack-env-drift" ''
      ${py} - <<'PY'
      import json, sys

      manifest = json.load(open("${manifest}"))
      errs = []

      for c in manifest:
          s = c["stack"]
          home = "komodo" if s == "komodo" else f"stacks/{s}"
          # null = file absent (nothing to compare); [] = file exists, empty.
          present = {label: set(ks) for label, ks in [
              (f"{home}/secrets.sops.json", c["secretsKeys"]),
              (f"{home}/secrets.example.env", c["exampleKeys"]),
              (f"tests/fixtures/stacks/{s}.sops.json", c["fixtureKeys"]),
          ] if ks is not None}
          built = set(c["builtKeys"])
          for label, ks in present.items():
              clash = sorted(ks & built)
              if clash:
                  errs.append(f"{s}: {label} stores {clash}, which env.nix "
                              f"builds — a value must live in one place")
          if len(present) < 2:
              continue
          labels = sorted(present)
          for i, a in enumerate(labels):
              for b in labels[i + 1:]:
                  only_a = sorted(present[a] - present[b])
                  only_b = sorted(present[b] - present[a])
                  if only_a or only_b:
                      errs.append(f"{s}: {a} vs {b} — "
                                  f"only in former: {only_a}, "
                                  f"only in latter: {only_b}")

      if errs:
          print("stack secret key drift (a key the template expects but the "
                "fixture lacks fails the suites; one the real file lacks fails "
                "activation):", file=sys.stderr)
          for e in errs:
              print("  - " + e, file=sys.stderr)
          sys.exit(1)
      print("stack secret keys OK (real, example and fixture agree per stack)")
      PY
    '';

  # loopback-binding and mk-stack-suite's probe list are both built from
  # `ports:`, which a `network_mode:` service has none of — so it PASSES them
  # with an empty set while bound to every interface. The only defence is to
  # make the set enumerable: declare each one, and error on a stale entry.
  host-network-declared =
    mkLint "host-network-declared" ''
      ${py} - <<'PY'
      import json, sys, yaml

      manifest = json.load(open("${manifest}"))

      DECLARED = {
          ("caddy", "caddy"):
              "host — the reverse proxy itself. It binds the tailnet IP "
              "directly ({$TAILNET_IP} in the Caddyfile) and terminates TLS "
              "for every vhost, so it cannot sit behind its own publish. Its "
              "`bind` directive IS the boundary that ports: would otherwise "
              "provide, which is why this one is safe to make invisible.",
          ("gatus", "gatus"):
              "host — the prober. Every stack in this fleet publishes on "
              "127.0.0.1:PORT, and a container on a bridge network CANNOT "
              "reach a loopback-bound host port (stacks/gatus/compose.yaml's "
              "own header records the same constraint). The shared `homelab` "
              "network is not a "
              "workaround either: only backrest, ntfy and part of media join "
              "it. On the host, one prober sees every loopback publish, every "
              "vhost through Caddy on the tailnet IP, and the VPS across the "
              "tailnet. It binds itself back down with web.address 127.0.0.1 "
              "in gatus.yaml, which gives the same exposure a loopback publish "
              "would — and its suite asserts that from another machine, "
              "because the generic probe cannot.",
          ("beszel", "beszel-agent"):
              "host — the collector. Without the host namespace /proc/net/dev "
              "is the container's own and network stats come out EMPTY; CPU, "
              "memory and disk I/O are fine either way (/proc/stat, "
              "/proc/meminfo and /proc/diskstats are not namespaced) and there "
              "is no HOST_PROC/HOST_SYS override anywhere in the codebase, so "
              "this is the only lever. The exposure argument is unusually easy "
              "here: with DISABLE_SSH=true the agent has NO listener at all — "
              "it is outbound-only, dialling the hub's loopback publish over a "
              "websocket — which is why docs/services.md's port cell for the agent "
              "row is `--` and 10453 was released. The hub itself is bridged "
              "and published 127.0.0.1:10452 like everything else.",
          ("silverbullet", "silverbullet_gitsync"):
              "host — the git mirror sidecar, and it LISTENS ON NOTHING. It "
              "is a loop that pushes the SilverBullet space to Forgejo's "
              "LOOPBACK publish (127.0.0.1:10550), which a bridged container "
              "cannot reach (the same constraint that makes stacks/gatus "
              "host-networked). Doing it this way keeps the Forgejo PAT on "
              "the host, needs no DNS, no wildcard certificate and no Caddy "
              "hop, and means a tailnet outage cannot stop the mirror. There "
              "is no inbound surface to bind down: the container has no "
              "server in it at all, so the invisibility this lint guards "
              "against costs nothing here. The SilverBullet server itself is "
              "bridged and published 127.0.0.1:10202 like everything else.",
          ("media", "qbittorrent"):
              "service:gluetun — the kill-switch, and the whole point of the "
              "media stack's design. qbittorrent has no network namespace of "
              "its own, so if gluetun dies it has NO route at all rather than "
              "falling back to the host's. Its UI is published by gluetun's "
              "127.0.0.1:10057 entry, which loopback-binding does check.",
          ("media", "bitmagnet"):
              "service:gluetun — the DHT crawler's traffic leaves only "
              "through the tunnel, the same kill-switch as qbittorrent's. Its "
              "UI is gluetun's 127.0.0.1:10059 publish, which loopback-binding "
              "checks; the DHT port is not published (the crawl needs no "
              "inbound) and gluetun's firewall drops it from the docker "
              "network.",
          ("media", "bitmagnet-db"):
              "service:gluetun — so Bitmagnet reaches it on 127.0.0.1 (docker "
              "names do not resolve inside gluetun's netns). It listens on "
              "127.0.0.1 only and nothing publishes it.",
          ("media", "armiger"):
              "service:gluetun — beside the Bitmagnet it polls on 127.0.0.1. "
              "Its Torznab proxy (8097) and status API (8096) are reachable "
              "as gluetun:<port> from the media stack's own network only "
              "(gluetun admits its docker subnet), and neither is published.",
      }

      found, errs = set(), []
      for c in manifest:
          with open(c["path"]) as f:
              compose = yaml.safe_load(f)
          for name, svc in (compose.get("services") or {}).items():
              mode = (svc or {}).get("network_mode")
              if not mode:
                  continue
              key = (c["stack"], name)
              found.add(key)
              if key not in DECLARED:
                  errs.append(
                      f"{c['stack']}/{name} sets network_mode: {mode!r} but is "
                      f"not declared in host-network-declared. That makes it "
                      f"INVISIBLE to loopback-binding and to mk-stack-suite's "
                      f"port probe — they build their lists from `ports:`, so "
                      f"this service passes them with an empty set rather than "
                      f"failing. Add an entry with the reason, or give it a "
                      f"loopback publish instead.")

      for key in sorted(DECLARED.keys() - found):
          errs.append(f"stale host-network declaration for {key[0]}/{key[1]} — "
                      f"it no longer sets network_mode. Remove the entry rather "
                      f"than leaving a standing permission.")

      if errs:
          print("network_mode problems:", file=sys.stderr)
          for e in errs:
              print("  - " + e, file=sys.stderr)
          sys.exit(1)
      print(f"network_mode declarations OK ({len(found)} services)")
      PY
    '';

  # backup-prepare.sh vs the stacks, BOTH directions (findings #36, #70).
  # Forward: sqlite_backup returns 0 for a missing source, so a wrong path
  # backs up nothing forever with a clean exit. Reverse (the direction that
  # actually lost Forgejo): every bind source is in a plan or a dump or
  # allowlisted, every stack has a dump or says why not, every database ENGINE
  # is dumped logically. Both allowlists are stale-checked.
  backup-coverage =
    mkLint "backup-coverage" ''
      ${stackDirsJson} > dirs.json
      ${py} - <<'PY'
      import json, re, sys, yaml

      manifest = json.load(open("${manifest}"))
      script = open("${(repo + "/nixos/backup-prepare.sh")}").read()

      # 🚨 finding #36: whole-tier mounts MUST be excluded or this lint is
      # vacuous — backrest binds /mnt/fast:ro, so every path sits inside a
      # declared mount. Only a SERVICE-SPECIFIC mount is evidence that some
      # container writes there.
      TIER_MOUNTS = {"/mnt", "/mnt/fast", "/mnt/slow"}
      mounts = set()
      containers = {}   # container_name -> {stack, env, mounts, image}
      nameless = []     # no container_name: invisible to every keyed leg
                        # below, so leg 3 checks them separately
      for c in manifest:
          with open(c["path"]) as f:
              compose = yaml.safe_load(f)
          for name, svc in (compose.get("services") or {}).items():
              svc_mounts = set()
              for v in svc.get("volumes") or []:
                  src = v.split(":")[0] if isinstance(v, str) else (v.get("source") or "")
                  if src.startswith("/mnt/"):
                      src = src.rstrip("/")
                      if src not in TIER_MOUNTS:
                          mounts.add(src)
                          svc_mounts.add(src)
              env = {}
              raw = svc.get("environment") or []
              if isinstance(raw, dict):
                  env = {k: str(v) for k, v in raw.items()}
              else:
                  for e in raw:
                      k, _, v = str(e).partition("=")
                      env[k] = v
              cn = svc.get("container_name")
              if cn:
                  containers[cn] = {
                      "stack": c["stack"],
                      "env": env,
                      "mounts": svc_mounts,
                      "image": svc.get("image") or "",
                  }
              else:
                  nameless.append({
                      "stack": c["stack"],
                      "service": name,
                      "image": svc.get("image") or "",
                  })

      errs, warns = [], []

      # --- sqlite_backup <name> <path> ------------------------------------
      calls = re.findall(r"^sqlite_backup\s+(\S+)\s+(\S+)\s*$", script, re.M)
      if not calls:
          errs.append("no sqlite_backup calls parsed from backup-prepare.sh — "
                      "the parser has rotted; fix it before trusting this lint")
      for name, path in calls:
          if not path.startswith("/mnt/"):
              errs.append(f"sqlite_backup {name}: {path} is not under /mnt")
              continue
          # The path must sit inside (or at) some declared bind-mount source.
          if not any(path == m or path.startswith(m + "/") for m in mounts):
              errs.append(
                  f"sqlite_backup {name} reads {path}, which is not inside any "
                  f"SERVICE-SPECIFIC /mnt bind mount declared by a compose "
                  f"file (whole-tier mounts like backrest's /mnt/fast:ro do "
                  f"not count — they would make this check vacuous). "
                  f"sqlite_backup returns 0 for a missing source, so this line "
                  f"backs up NOTHING and exits clean.")

      # --- the pg_dumpall loop --------------------------------------------
      m = re.search(r"^for svc in ([^;]+); do", script, re.M)
      if not m:
          errs.append("could not parse the pg_dumpall `for svc in ...` loop — "
                      "the parser has rotted")
      else:
          for svc in m.group(1).split():
              cn = f"{svc}_db"
              if cn not in containers:
                  warns.append(
                      f"pg_dumpall loop names '{svc}' but no compose file has "
                      f"container_name: {cn} — expected while that stack is "
                      f"still on the roadmap, a silent no-dump once it exists")
                  continue
              stack, env = containers[cn]["stack"], containers[cn]["env"]
              if env.get("POSTGRES_USER") != svc:
                  errs.append(
                      f"{stack}: {cn} has POSTGRES_USER="
                      f"{env.get('POSTGRES_USER')!r}, but backup-prepare.sh "
                      f"runs `pg_dumpall -U {svc}`. The dump fails and the "
                      f"only signal is rc=1 in a unit nobody reads.")

      # =====================================================================
      # REVERSE LEG: start from the stacks, not from the backup script
      # =====================================================================
      enum = json.load(open("dirs.json"))
      plans = json.load(open("${(repo + "/stacks/backrest/config.template.json")}"))["plans"]

      def swallowed(path, excludes):
          """Is EVERYTHING under `path` excluded from this plan?

          Restic's excludes are path globs; the two shapes that occur here are
          a literal prefix (/mnt/fast/karakeep/meili/**) and a name anywhere
          (**/cache/**). A pattern that only matches files inside the
          directory (**/*.log) is not swallowing, and is ignored.
          """
          for pat in excludes:
              p = pat[:-3] if pat.endswith("/**") else pat
              if p.startswith("**/"):
                  tail = p[3:]
                  if "*" in tail:
                      continue
                  parts = path.split("/")
                  for i in range(len(parts)):
                      if "/".join(parts[:i + 1]).endswith("/" + tail):
                          return pat
              elif path == p or path.startswith(p + "/"):
                  return pat
          return None

      # --- what the dumps cover -------------------------------------------
      # A dump covers a bind source when it reads a file inside it (sqlite) or
      # when it dumps a container that mounts it (pg/mysql: the dump lands in
      # /mnt/fast/_dumps, so the datadir itself is what the coverage is FOR).
      dumped_containers = {cn for cn in containers if re.search(
          r"(?:docker exec|require_running)\s+" + re.escape(cn) + r"\b", script)}
      if m:
          dumped_containers |= {f"{s}_db" for s in m.group(1).split()
                                if f"{s}_db" in containers}
      # authentik_db is dumped over ssh from the VPS in the same script; it is
      # in `containers` via headscale-vps/authentik/compose.yaml but has no
      # /mnt mount on this host, so it never reaches the path legs below.

      dump_covered = set()
      for _name, path in calls:
          for src in mounts:
              if path == src or path.startswith(src + "/"):
                  dump_covered.add(src)
      for cn in dumped_containers:
          dump_covered |= containers[cn]["mounts"]

      # --- 1. every bind source is backed up, or explicitly is not ---------
      # Keys are checked for staleness below: when a path stops being a bind
      # source, or starts being backed up, its entry here becomes an error.
      NOT_BACKED_UP = {
          "/mnt/slow/data":
              "The media library and the download scratch beneath it. Tens to "
              "hundreds of GB of re-acquirable content, and the slow-volume "
              "plan is an explicit include list this is deliberately not on. "
              "The *arr databases that DESCRIBE the library are dumped, so a "
              "restore rebuilds the metadata and re-acquires the files.",
          "/mnt/slow/data/downloads": "See /mnt/slow/data — in-flight torrents.",
          "/mnt/slow/data/media": "See /mnt/slow/data — the library itself.",
          "/mnt/slow/frigate":
              "Recordings, clips and exports: re-recordable by definition and "
              "the largest thing on the host. frigate.db, the event/review "
              "index that gives them meaning, IS dumped. Adding this path "
              "would blow the retention budget for everything else.",
          "/mnt/slow/beszel-fsprobe":
              "An intentionally EMPTY marker directory. Beszel's agent "
              "statfs()es it to report the slow tier's usage; there is "
              "nothing in it to back up, now or ever.",
          "/mnt/fast/backrest/cache":
              "restic's own cache (XDG_CACHE_HOME), rebuilt from the "
              "repository on demand. Backing a backup tool's cache up into "
              "the repository it caches is circular.",
          "/mnt/fast/backrest/data":
              "Backrest's operation log — the UI's history of past runs. Not "
              "needed to restore: restic reads the repository itself, and the "
              "credentials for it (RESTIC_PASSWORD, the storage-box key) come "
              "from sops, not from here.",
          "/mnt/fast/jellyfin/cache":
              "Transcodes and image cache, regenerated on demand. "
              "jellyfin.db and library.db are dumped separately.",
          "/mnt/fast/bitmagnet/pgdata":
              "Bitmagnet's DHT index: tens of GB of torrent metadata crawled "
              "from the public DHT, which a fresh crawler rebuilds on its own. "
              "Nothing in it is ours — Armiger's tags are recomputed from the "
              "names, and the media stack's state (what was requested, "
              "grabbed and imported) lives in the arrs' dumped databases. A "
              "nightly dump would be the largest file in the backup for "
              "content worth nothing on restore. See bitmagnet_db in "
              "ENGINES_NOT_DUMPED.",
          "/mnt/fast/ntfy/cache":
              "ntfy's message cache (cache-file): the recent-message buffer "
              "for clients that were offline, minutes to hours of value. The "
              "auth/ACL database in lib/ is the part that matters and it is "
              "dumped.",
          "/mnt/fast/shelfmark/tmp":
              "Download scratch; shelfmark's entrypoint repairs it at every "
              "start.",
          "/mnt/fast/immich/model-cache":
              "The CLIP/face-recognition model weights — several GB, "
              "re-downloaded on first use, identical for every install.",
          "/mnt/fast/karakeep/meili":
              "The Meilisearch index, rebuilt from karakeep's sqlite database "
              "(which is dumped). Restoring a search index is slower than "
              "reindexing it.",
          "/mnt/fast/docspace/logs":
              "Log output from the monolith's supervisord children.",
          "/mnt/slow/victorialogs":
              "VictoriaLogs' entire store — per-day partitions, indexes and "
              "all — capped natively at 100GiB by "
              "-retention.maxDiskSpaceUsageBytes plus the du quota alarm as "
              "failsafe. Not backed up on purpose, and the "
              "reason is stronger than 'it is big': these are OBSERVATIONS "
              "ABOUT a fleet whose real state is backed up elsewhere. A "
              "restore replaying months of logs from a host that no longer "
              "exists is not neutral, it is misleading — every dashboard "
              "would show a period the rebuilt system did not live through. "
              "The slow-volume plan is an explicit include list and this is "
              "deliberately not on it; grafana.db (the dashboards and saved "
              "queries that give the logs meaning) IS dumped, so a restore "
              "comes back with the tooling and an honest empty window.",
      }
      uncovered = []
      for src in sorted(enum["sources"]):
          stacks = "/".join(enum["sources"][src])
          if src in dump_covered:
              continue
          why_not = "no Backrest plan includes it"
          for plan in plans:
              if not any(src == p or src.startswith(p.rstrip("/") + "/")
                         for p in plan["paths"]):
                  continue
              hit = swallowed(src, plan.get("excludes") or [])
              if not hit:
                  why_not = None
                  break
              why_not = f"plan {plan['id']} excludes it ({hit})"
          if why_not is None:
              continue
          if src in NOT_BACKED_UP:
              continue
          uncovered.append(
              f"{stacks}: {src} holds persistent data and is in NO backup — "
              f"{why_not}, and no dump in backup-prepare.sh reads it. Either "
              f"add it (a Backrest plan path, or a dump if it is a live "
              f"database) or add it to NOT_BACKED_UP in this lint with the "
              f"reason it is worth nothing. Silence is what lost Forgejo.")
      errs += uncovered

      for src in sorted(set(NOT_BACKED_UP) - set(enum["sources"])):
          errs.append(f"stale NOT_BACKED_UP entry {src}: no compose file "
                      f"bind-mounts it any more. Remove it rather than "
                      f"leaving a standing exemption.")
      for src in sorted(set(NOT_BACKED_UP) & dump_covered):
          errs.append(f"{src} is in NOT_BACKED_UP but backup-prepare.sh now "
                      f"dumps from it. Remove the exemption.")

      # --- 2. every stack has a dump, or says why it does not --------------
      # A raw file copy is only consistent for data nothing is writing through
      # a journal. This is the leg Forgejo needed: its tree WAS in the
      # fast-volume plan, so leg 1 was happy, and the file it was copying was a
      # live WAL-mode sqlite database.
      STACKS_WITHOUT_DUMPS = {
          "actual":
              "EVALUATION stack, deliberately dump-less for the trial: "
              "account.sqlite is a live-writer SQLite database, so the raw "
              "copy inside the fast-volume plan can snapshot torn — an "
              "accepted risk while the only data is bake-off test entries. "
              "The compose header carries the graduation line to add "
              "(`sqlite_backup actual "
              "/mnt/fast/actual/server-files/account.sqlite`); this entry "
              "must be REMOVED in the same commit that adds it.",
          "backrest":
              "No database. config.json is re-seeded from "
              "config.template.json + the stack env by config-init on every "
              "deploy, and nothing else here is needed to restore FROM the "
              "repository.",
          "caddy":
              "No database. data/ holds the ACME account key and issued "
              "certificates and config/ holds Caddy's autosave — both are "
              "re-obtained from Let's Encrypt on a fresh start (DNS-01, "
              "credentials in sops). Raw-copied by the fast-volume plan "
              "anyway.",
          "notes-sync":
              "No database engine. rmfakecloud's store and syncthing's "
              "config and synced trees are plain files, consistent as a raw "
              "copy; syncthing's index-v2 is excluded from the plan and "
              "rebuilt from the files themselves.",
          "silverbullet":
              "No database engine at all: the space is a directory of "
              "markdown files, which is the entire point of the app, and a "
              "raw copy of markdown is consistent. The fast-volume plan "
              "includes /mnt/fast/silverbullet/space with no exclude "
              "touching it. The git mirror in Forgejo is NOT the backup and "
              "does not excuse this — it only holds what has been committed "
              "and pushed, and it lives on the same host.",
          "proton":
              "No database engine. The archive is a maildir (one file per "
              "message, append-only — Sync Pull + Expunge None), consistent "
              "as a raw copy inside the slow-volume-selective plan; "
              "auth.json is a small, rarely-rewritten JSON raw-copied by the "
              "fast plan, restorable only together with the bridge password "
              "in the encrypted secrets.sops.json.",
      }
      stacks_with_dumps = {s for src in dump_covered
                           for s in enum["sources"].get(src, [])}
      for stack in sorted(enum["byStack"]):
          if stack in stacks_with_dumps or stack in STACKS_WITHOUT_DUMPS:
              continue
          errs.append(
              f"stack {stack!r} keeps persistent data in "
              f"{', '.join(enum['byStack'][stack])} and backup-prepare.sh "
              f"dumps NOTHING for it. If it has a database, a raw copy of it "
              f"inside the Backrest plan is a torn snapshot, not a backup "
              f"(Forgejo, for a year). If it genuinely has none, add it to "
              f"STACKS_WITHOUT_DUMPS with the reason.")
      for stack in sorted(set(STACKS_WITHOUT_DUMPS) - set(enum["byStack"])):
          errs.append(f"stale STACKS_WITHOUT_DUMPS entry {stack!r}: it has no "
                      f"/mnt bind mounts any more. Remove it.")
      for stack in sorted(set(STACKS_WITHOUT_DUMPS) & stacks_with_dumps):
          errs.append(f"{stack} is in STACKS_WITHOUT_DUMPS but now has a dump. "
                      f"Remove the exemption.")

      # --- 3. every database ENGINE is dumped logically --------------------
      # Redis is deliberately not on this list: the two instances that persist
      # anything (dawarich's sidekiq queue, wger's cache) hold reconstructible
      # state, and their append-only files raw-copy acceptably.
      ENGINE_RE = re.compile(r"(postgres|postgis|mariadb|mysql)", re.I)
      # A database engine whose contents are worth nothing on restore, by
      # name and with the reason; its datadir needs a NOT_BACKED_UP entry too.
      ENGINES_NOT_DUMPED = {
          "bitmagnet_db":
              "Bitmagnet's DHT index, regenerable by re-crawling — see "
              "/mnt/fast/bitmagnet/pgdata in NOT_BACKED_UP.",
      }
      for cn in sorted(ENGINES_NOT_DUMPED):
          if cn not in containers or not ENGINE_RE.search(containers[cn]["image"]):
              errs.append(f"stale ENGINES_NOT_DUMPED entry {cn!r}: no compose "
                          f"file runs a database engine under that name. "
                          f"Remove it.")
          elif cn in dumped_containers:
              errs.append(f"{cn} is in ENGINES_NOT_DUMPED but backup-prepare.sh "
                          f"now dumps it. Remove the exemption.")
      for cn, info in sorted(containers.items()):
          if (not ENGINE_RE.search(info["image"]) or cn in dumped_containers
                  or cn in ENGINES_NOT_DUMPED):
              continue
          errs.append(
              f"{info['stack']}: {cn} runs a database engine "
              f"({info['image']}) that backup-prepare.sh never dumps. A "
              f"file-level copy of a live datadir does not reliably restore, "
              f"and the plans exclude **/pgdata/** precisely because of that "
              f"— so this database is currently in no backup at all.")
      # backup-prepare.sh execs FIXED names, so for an ENGINE the missing
      # container_name is itself the defect — and legs 1/2 both pass it.
      for info in sorted(nameless, key=lambda i: (i["stack"], i["service"])):
          if not ENGINE_RE.search(info["image"]):
              continue
          errs.append(
              f"{info['stack']}: service {info['service']!r} runs a database "
              f"engine ({info['image']}) but sets no container_name, so "
              f"backup-prepare.sh cannot exec it and the database can never "
              f"be dumped. Give it a container_name and wire a dump.")

      for w in warns:
          print("  WARN " + w, file=sys.stderr)
      if errs:
          print("Backup coverage problems:", file=sys.stderr)
          for e in errs:
              print("  - " + e, file=sys.stderr)
          sys.exit(1)
      print(f"Backup coverage OK ({len(calls)} sqlite paths, "
            f"{len(warns)} not-yet-built); reverse leg: "
            f"{len(enum['sources'])} bind sources across "
            f"{len(enum['byStack'])} stacks, "
            f"{len(NOT_BACKED_UP)} paths and {len(STACKS_WITHOUT_DUMPS)} "
            f"stacks exempt by name, "
            f"{len(dumped_containers)} database containers dumped")
      PY
    '';

  # An docs/services.md row claiming FwdAuth must have a Caddy handle that imports
  # `protected` — the Auth cell is the only written record of intended posture
  # and it has been wrong three times. The reverse direction is overview-sync's
  # job and the blueprint half is forward-auth-coverage's.
  auth-column-parity =
    mkLint "auth-column-parity" ''
      ${py} - <<'PY'
      import re, sys

      overview = open("${overviewMd}").read()

      ${pyCaddyHandles}
      # Keyed on PORT, not on the row's name: "Firefly III" is served at
      # firefly.svc and "OnlyOffice DocSpace" at onlyoffice.svc, so any slug
      # heuristic degrades exactly the rows most worth covering to a warning.
      by_port = {}
      for r in caddy_handles("${(repo + "/stacks/caddy/Caddyfile")}").values():
          if not r["ports"]:
              continue
          # A handle may hold several reverse_proxy lines (vaultwarden splits
          # /admin off); `protected` is true if ANY path in it is.
          port = r["ports"][-1]
          prev = by_port.get(port)
          by_port[port] = {
              "host": r["host"] or (prev or {}).get("host"),
              "protected": r["protected"] or bool((prev or {}).get("protected")),
          }

      assert by_port.get(10401, {}).get("protected"), (
          "auth-column-parity found no protected bentopdf pilot on 10401 — the "
          "Caddyfile parser has rotted; fix it before trusting this lint")

      # --- services.md rows --------------------------------------------------
      errs, warns, checked = [], [], 0
      for line in overview.splitlines():
          cells = [c.strip() for c in line.strip().strip("|").split("|")]
          if len(cells) < 5 or not re.search(r"\d", cells[2] or ""):
              continue
          name, port_cell, auth = cells[0], cells[2], cells[3]
          # Struck-through rows are parked/deferred by design.
          if name.startswith("~~"):
              continue
          if "FwdAuth" not in auth:
              continue
          checked += 1
          ports = [int(p) for p in re.findall(r"\b(\d{4,5})\b", port_cell)]
          hit = next((by_port[p] for p in ports if p in by_port), None)
          if hit is None:
              warns.append(f"{name!r} is marked FwdAuth but no Caddy handle "
                           f"proxies any of its ports {ports} — expected while "
                           f"the stack is still on the roadmap")
              continue
          if not hit["protected"]:
              errs.append(
                  f"{name!r} is marked FwdAuth in docs/services.md but the Caddy "
                  f"handle for {hit['host']} does not `import protected` — the "
                  f"inventory claims an authentication that is not there.")

      for w in warns:
          print("  WARN " + w, file=sys.stderr)
      if errs:
          print("Auth column problems:", file=sys.stderr)
          for e in errs:
              print("  - " + e, file=sys.stderr)
          sys.exit(1)
      print(f"Auth column OK ({checked} FwdAuth rows, {len(warns)} not routed yet)")
      PY
    '';

  # The one lint that IMPOSES auth rather than validating an opt-in.
  # forward-auth-coverage and auth-column-parity both start from a route that
  # already claims protection, so `handle @new { reverse_proxy localhost:X }`
  # passed the whole gate — and several apps here make the FIRST caller to log
  # in the owner (docs/for-shame.md). Every vhost must now be forward-authed,
  # in the OIDC contract, or named below with the reason its own auth is
  # enough. Stale entries are an error, so closing a hole forces the note out.
  # docs/decisions.md, AS-5.
  auth-coverage-required =
    mkLint "auth-coverage-required" ''
      ${py} - <<'PY'
      import glob, re, sys, yaml

      ${pyCaddyHandles}
      handles = caddy_handles("${(repo + "/stacks/caddy/Caddyfile")}")

      # The OIDC contract is read from the blueprints that ARE it, not from a
      # second list here that could drift. redirect_uris ONLY: a blueprint also
      # names the issuer and sometimes an icon URL, and counting those would
      # hand a vhost an authentication it does not have.
      class Loose(yaml.SafeLoader):
          pass
      Loose.add_multi_constructor(
          "!", lambda loader, suffix, node:
          loader.construct_scalar(node)
          if isinstance(node, yaml.ScalarNode) else None)

      def redirect_hosts(node):
          if isinstance(node, dict):
              for k, v in node.items():
                  if k == "redirect_uris" and isinstance(v, list):
                      for uri in v:
                          url = uri.get("url", "") if isinstance(uri, dict) else uri
                          m = re.match(r"https?://([A-Za-z0-9.-]+)", str(url))
                          if m:
                              yield m.group(1)
                  else:
                      yield from redirect_hosts(v)
          elif isinstance(node, list):
              for item in node:
                  yield from redirect_hosts(item)

      # A SAML service provider's equivalent is its ACS URL (*-saml.yaml).
      def acs_hosts(node):
          if isinstance(node, dict):
              for k, v in node.items():
                  if k == "acs_url":
                      m = re.match(r"https?://([A-Za-z0-9.-]+)", str(v))
                      if m:
                          yield m.group(1)
                  else:
                      yield from acs_hosts(v)
          elif isinstance(node, list):
              for item in node:
                  yield from acs_hosts(item)

      oidc_hosts = set()
      bp_dir = "${(repo + "/headscale-vps/authentik/blueprints/custom")}"
      for f in sorted(glob.glob(bp_dir + "/*-oidc.yaml")):
          with open(f) as fh:
              oidc_hosts |= set(redirect_hosts(yaml.load(fh, Loose)))
      for f in sorted(glob.glob(bp_dir + "/*-saml.yaml")):
          with open(f) as fh:
              oidc_hosts |= set(acs_hosts(yaml.load(fh, Loose)))

      protected_hosts = {r["host"] for r in handles.values()
                         if r["protected"] and r["host"]}

      # Parser-rot sentinels, one per leg: a Caddyfile that stops parsing, or a
      # blueprint glob that stops matching, would otherwise turn this lint into
      # a demand that every vhost be exempted — loud — OR, with the table
      # already seeded, a false green on the hosts in it.
      assert "bentopdf.svc.idanreed.com" in protected_hosts, (
          f"auth-coverage-required parsed {len(handles)} handles but found no "
          "protected bentopdf pilot — the Caddyfile parser has rotted")
      assert "paperless.svc.idanreed.com" in oidc_hosts, (
          f"auth-coverage-required found OIDC hosts {sorted(oidc_hosts)} but "
          "not paperless — the blueprint glob has rotted")

      # Every vhost that answers on the tailnet without forward auth and
      # without a native OIDC login. A reason beginning TODO plus decide (with
      # the em dash) is deliberate and still passes; run.sh deploy-check greps
      # for that marker and lists them for the operator.
      UNAUTHENTICATED_OK = {
          "jellyfin.svc.idanreed.com":
              "Authentik accounts over LDAP, checked server-side by its "
              "plugin, plus the local admin (no OIDC on purpose: TV and "
              "mobile clients cannot follow an OIDC redirect), and every "
              "native client app would break on a forward-auth 302.",
          "seerr.svc.idanreed.com":
              "session auth against Jellyfin accounts; its mobile and API "
              "clients authenticate themselves.",
          "homeassistant.svc.idanreed.com":
              "/api/webhook/* is unauthenticated BY DESIGN — it is what the "
              "mobile app posts location to — and every bearer-token REST and "
              "websocket client would be bounced to a login page.",
          "rmfakecloud.svc.idanreed.com":
              "the tablet is a non-interactive client holding an rmfakecloud "
              "JWT that cannot follow a 302, and only /ui/* is a browser path.",
          "vlogs-ingest.svc.idanreed.com":
              "a bearer-token write endpoint for Alloy, which cannot follow a "
              "302. The Caddyfile's fail-closed guard is the control.",
          "idun.svc.idanreed.com":
              "its own email + password accounts (no generic OIDC: Google "
              "sign-in only), and /api/* carries sign-up, login and all data "
              "for the desktop app, API tokens and PWA sync, none of which "
              "can follow a 302. Accounts are isolated, with no owner or "
              "admin for a first caller to claim.",
          "ntfy.svc.idanreed.com":
              "TODO: decide — anonymous read-write, ACCEPTED for now in "
              "stacks/ntfy/server.yml. Forward auth is "
              "NOT the fix: the VPS publishes alerts through Caddy and a 302 "
              "would swallow them, so closing it means deny-all plus tokens.",
      }

      errs, routed = [], {}
      for name, r in sorted(handles.items()):
          host = r["host"]
          if host is None:
              errs.append(f"handle @{name} has no `@{name} host ...` matcher, "
                          f"so its auth posture cannot be classified")
              continue
          routed[host] = r
          covered = r["protected"] or host in oidc_hosts
          if covered and host in UNAUTHENTICATED_OK:
              errs.append(f"stale exemption for {host} — it is now "
                          f"{'forward-authed' if r['protected'] else 'in the OIDC contract'}. "
                          f"Remove the entry rather than leaving a standing "
                          f"permission.")
          elif not covered and host not in UNAUTHENTICATED_OK:
              errs.append(f"vhost {host} (handle @{name}) neither imports "
                          f"protected nor appears in an Authentik OIDC "
                          f"blueprint, and has no UNAUTHENTICATED_OK entry. Any "
                          f"tailnet peer reaches it — and for the first-login-"
                          f"owns-it apps that is the whole account. Add "
                          f"`import protected`, wire OIDC, or add an entry here "
                          f"with the reason its own auth is sufficient.")

      for host in sorted(set(UNAUTHENTICATED_OK) - set(routed)):
          errs.append(f"stale exemption for {host} — no Caddy handle serves it "
                      f"any more. Remove the entry.")

      if errs:
          print("Auth coverage problems:", file=sys.stderr)
          for e in errs:
              print("  - " + e, file=sys.stderr)
          sys.exit(1)
      todo = sorted(h for h, why in UNAUTHENTICATED_OK.items()
                    if why.startswith("TODO: decide"))
      print(f"Auth coverage OK ({len(routed)} vhosts: "
            f"{len(protected_hosts & set(routed))} forward-authed, "
            f"{len(oidc_hosts & set(routed))} OIDC, "
            f"{len(UNAUTHENTICATED_OK)} exempt of which {len(todo)} "
            f"still 'TODO: decide')")
      PY
    '';

  # Every Caddy vhost must be probed BOTH ways, because each probe is blind to
  # what the other catches: the path probe traverses Caddy, TLS and the outpost
  # but stops at a 302; the service probe proves the app answers but sees none
  # of that. The path half is the only structural guard on findings #15 and #27
  # — healthy container, every browser request failing on the Host header.
  gatus-target-coverage =
    mkLint "gatus-target-coverage" ''
      ${py} - <<'PY'
      import re, sys, yaml

      gatus = yaml.safe_load(open("${(repo + "/stacks/gatus/gatus.yaml")}"))

      ${pyCaddyHandles}
      vhosts = {}
      for r in caddy_handles("${(repo + "/stacks/caddy/Caddyfile")}").values():
          if r["host"] and r["ports"]:
              vhosts.setdefault(r["host"], set()).update(r["ports"])
      if "bentopdf.svc.idanreed.com" not in vhosts:
          sys.exit("gatus-target-coverage found no bentopdf vhost — the "
                   "Caddyfile parser has rotted; fix it before trusting this "
                   "lint")

      probed_hosts, probed_ports = set(), set()
      for e in gatus.get("endpoints") or []:
          url = e.get("url") or ""
          m = re.match(r"https://([^/]+)", url)
          if m:
              probed_hosts.add(m.group(1))
          m = re.match(r"http://127\.0\.0\.1:(\d+)", url)
          if m:
              probed_ports.add(int(m.group(1)))

      # Named exemptions, port -> reason. A SERVICE probe may be skipped where a
      # loopback fetch cannot mean anything; the PATH probe is never exempt,
      # because that is the half catching the host-header class of bug.
      EXEMPT_SERVICE = {
          10450: "gatus itself. A service probe here is a tautology — if gatus "
                 "can run the check, the answer is yes — so it would satisfy "
                 "this lint while proving nothing. Its PATH probe is not "
                 "exempt and does real work: it traverses Caddy, so it covers "
                 "the route, the wildcard cert and the outpost, none of which "
                 "gatus can see from the inside.",
      }

      errs = []
      for host in sorted(vhosts):
          if host not in probed_hosts:
              errs.append(
                  f"{host} is routed by Caddy but has NO gatus path probe. Add "
                  f"an endpoint for https://{host}/ in stacks/gatus/gatus.yaml "
                  f"— and if that route imports `protected`, its conditions "
                  f"must be [STATUS] == 302 with client.ignore-redirect, NOT "
                  f"200: an unauthenticated request is supposed to redirect, "
                  f"and accepting 200-399 turns the probe into an Authentik "
                  f"liveness check wearing the service's name")
          for port in sorted(vhosts[host]):
              if port in probed_ports or port in EXEMPT_SERVICE:
                  continue
              errs.append(
                  f"{host} proxies to localhost:{port} but gatus has NO "
                  f"service probe for it. The path probe alone is blind to the "
                  f"app whenever a protected route 302s first — it would stay "
                  f"green with the service dead")

      # An exemption that no longer applies is a silent hole.
      routed_ports = {p for ports in vhosts.values() for p in ports}
      for port in EXEMPT_SERVICE:
          if port not in routed_ports:
              errs.append(
                  f"EXEMPT_SERVICE lists {port}, but no Caddy handle proxies "
                  f"to it any more. Remove the entry — a stale exemption "
                  f"quietly excuses whatever takes that port next")

      if errs:
          print("gatus target coverage problems:", file=sys.stderr)
          for e in errs:
              print("  - " + e, file=sys.stderr)
          sys.exit(1)
      n_ports = sum(len(p) for p in vhosts.values())
      print(f"Gatus target coverage OK ({len(vhosts)} vhosts, {n_ports} "
            f"upstream ports, all probed both ways)")
      PY
    '';

  # policy.hujson switches the tailnet to default-deny, so a policy headscale
  # refuses to load means nothing reaches anything.
  #
  # `policy check` is a frontend for a running server unless it is told to open
  # the database itself, so the check runs against a throwaway sqlite in the
  # build dir: the minimal config below is only what headscale needs to open
  # one. No users exist there, and an unknown `user@` resolves to an empty set
  # rather than an error, so this validates the policy's structure and rules,
  # not its user references.
  headscale-policy =
    mkLintDrv "headscale-policy" { nativeBuildInputs = [ pkgs.headscale ]; } ''
      export HOME=$PWD
      cp ${repo + "/headscale-vps/policy.hujson"} ./policy.hujson
      cat > ./config.yaml <<'EOF'
      server_url: http://127.0.0.1:8080
      noise:
        private_key_path: ./noise_private.key
      database:
        type: sqlite
        sqlite:
          path: ./db.sqlite
      prefixes:
        v4: 100.64.0.0/10
        v6: fd7a:115c:a1e0::/48
      dns:
        magic_dns: false
        override_local_dns: false
      EOF
      echo "==> headscale version: $(headscale version 2>&1 | head -1)"
      if headscale -c ./config.yaml policy check \
           --bypass-grpc-and-access-database-directly --force \
           --file ./policy.hujson; then
        echo "policy OK"
      else
        echo "headscale policy check failed" >&2
        exit 1
      fi
    '';

  # Komodo deploys exactly the stacks komodo/sync/stacks.toml declares, with
  # delete mode on: a stack missing from it is never deployed, and one REMOVED
  # from it is torn down. Every block must also keep the shape the deploy path
  # relies on — a git stack cloned from Forgejo, the rendered env passed but
  # untracked, the ciphertext it renders from tracked as Redeploy, and every
  # bind-mounted repo file re-bound by whatever deploy lands it.
  komodo-sync-coverage =
    let
      stackInfo = map (n: rec {
        name = n;
        hasEnv = builtins.pathExists (../fixtures/stacks + "/${n}.sops.json");
        # Stacks that render a part for this one (stacks/<other>/env.<n>.nix).
        sources = lib.filter (o: o != n && builtins.pathExists (repo + "/stacks/${o}/env.${n}.nix")) stackNames;
        sourcesReadShared = lib.any (
          o: lib.hasInfix "shared \"" (builtins.readFile (repo + "/stacks/${o}/env.${n}.nix"))
        ) sources;
        # env.nix or any env.<part>.nix (nixos/modules/stack-env.nix).
        readsShared = lib.any (
          f: lib.hasInfix "shared \"" (builtins.readFile (repo + "/stacks/${n}/${f}"))
        ) (
          lib.attrNames (
            lib.filterAttrs (
              f: t: t == "regular" && builtins.match "env(\\.[a-z0-9-]+)?\\.nix" f != null
            ) (builtins.readDir (repo + "/stacks/${n}"))
          )
        );
      }) stackNames;
    in
    mkLint "komodo-sync-coverage" ''
      ${py} - <<'PY'
      import json, re, sys, tomllib
      import yaml

      stacks = json.loads(${builtins.toJSON (builtins.toJSON stackInfo)})
      import os
      syncdir = "${repo + "/komodo/sync"}"
      # A filtered copy: a developer's local plaintext .env must never reach
      # the world-readable store.
      stacksdir = "${builtins.path {
        path = repo + "/stacks";
        name = "stacks-sans-env";
        filter = p: _: baseNameOf p != ".env";
      }}"
      declared = tomllib.load(open(f"{syncdir}/stacks.toml", "rb")).get("stack", [])
      fleet = tomllib.load(open("${repo + "/komodo/fleet.toml"}", "rb"))
      errs = []

      # komodo/sync/ is what `apply` syncs: stacks only. The sync and `apply`
      # live in komodo/fleet.toml — declared in the synced files, a running
      # `apply` would have to update itself, which Komodo refuses.
      for f in sorted(os.listdir(syncdir)):
          if f.endswith(".toml"):
              other = set(tomllib.load(open(f"{syncdir}/{f}", "rb"))) - {"stack"}
              if other:
                  errs.append(f"komodo/sync/{f} declares {sorted(other)} — only [[stack]] "
                              f"blocks belong in the synced files (komodo/fleet.toml holds the rest)")

      by_name = {}
      for b in declared:
          if b["name"] in by_name:
              errs.append(f"stack {b['name']!r} is declared twice")
          by_name[b["name"]] = b
      want = {s["name"]: s for s in stacks}
      for n in sorted(set(want) - set(by_name)):
          errs.append(f"stacks/{n} has no [[stack]] block in komodo/sync/stacks.toml "
                      f"— Komodo will never deploy it")
      for n in sorted(set(by_name) - set(want)):
          errs.append(f"komodo/sync/stacks.toml declares {n!r} but stacks/{n}/compose.yaml "
                      f"does not exist (komodo/ and forgejo/ are host-run, never stacks)")

      fixed = {"server": "Local", "git_provider": "forgejo:3000", "git_https": False,
               "git_account": "komodo", "repo": "idan/BasicBastardSelfhosted",
               "branch": "main", "file_paths": ["compose.yaml"]}
      for n, s in sorted(want.items()):
          b = by_name.get(n)
          if b is None:
              continue
          if b.get("tags") != ["gitops"]:
              errs.append(f"{n}: tags must be [\"gitops\"] — the fleet sync's match_tags; "
                          f"an untagged block is silently ignored")
          if b.get("deploy"):
              errs.append(f"{n}: `deploy = true` — the sync's deploy reads a stale "
                          f"cache (upstream #1120); the apply procedure deploys")
          c = b.get("config", {})
          for k, v in fixed.items():
              if c.get(k) != v:
                  errs.append(f"{n}: config.{k} is {c.get(k)!r}, must be {v!r}")
          if c.get("webhook_enabled", True):
              errs.append(f"{n}: webhook_enabled must be false — the one deploy "
                          f"entry point is the apply procedure's webhook")
          if c.get("run_directory") != f"stacks/{n}":
              errs.append(f"{n}: run_directory must be 'stacks/{n}'")
          if c.get("environment"):
              errs.append(f"{n}: config.environment is set — Komodo would write its own env "
                          f"file; secrets come only from /run/stack-env/{n}.env")
          env = c.get("additional_env_files", [])
          source_paths = {f"../{o}/secrets.sops.json" for o in s["sources"]}
          secret_paths = {"secrets.sops.json", "../../secrets/shared.sops.json"} | source_paths
          files = {f["path"]: f.get("requires") for f in c.get("config_files", [])
                   if f["path"] in secret_paths}
          if s["sources"] and not s["hasEnv"]:
              # Reads another stack's part by env_file only: nothing to
              # interpolate, and that stack's ciphertext redeploys it.
              if env:
                  errs.append(f"{n}: its env is another stack's part, read by env_file — "
                              f"no additional_env_files")
              for pth in sorted(source_paths):
                  if files.get(pth) != "Redeploy":
                      errs.append(f"{n}: config_files must track {pth} as Redeploy — "
                                  f"its env is rendered from it")
              shared = files.get("../../secrets/shared.sops.json")
              if s["sourcesReadShared"] and shared != "Redeploy":
                  errs.append(f"{n}: the part it reads uses the shared file, so config_files "
                              f"must track ../../secrets/shared.sops.json as Redeploy")
              if not s["sourcesReadShared"] and shared is not None:
                  errs.append(f"{n}: tracks the shared file but the part it reads never uses it")
          elif s["hasEnv"]:
              if env != [{"path": f"/run/stack-env/{n}.env", "track": False}]:
                  errs.append(f"{n}: additional_env_files must be exactly "
                              f"[{{ path = \"/run/stack-env/{n}.env\", track = false }}] — "
                              f"passed for interpolation, never tracked (plaintext)")
              if files.get("secrets.sops.json") != "Redeploy":
                  errs.append(f"{n}: config_files must track secrets.sops.json as "
                              f"Redeploy, or a secrets change never redeploys it")
              shared = files.get("../../secrets/shared.sops.json")
              if s["readsShared"] and shared != "Redeploy":
                  errs.append(f"{n}: its env.nix reads the shared file, so config_files "
                              f"must track ../../secrets/shared.sops.json as Redeploy")
              if not s["readsShared"] and shared is not None:
                  errs.append(f"{n}: tracks the shared file but its env.nix never reads it")
          elif env or files:
              errs.append(f"{n}: has no secrets, so no additional_env_files or secrets config_files")

          # Every repo file a service bind-mounts is tracked as Restart for its
          # consumers: an untracked file never counts as a change (the push
          # deploys nothing), and `up -d` alone never re-binds a single-file
          # mount — a restart re-binds by path.
          want_cf = {}
          comp = yaml.safe_load(open(f"{stacksdir}/{n}/compose.yaml"))
          for svc, sd in (comp.get("services") or {}).items():
              for v in sd.get("volumes") or []:
                  src = v.split(":")[0] if isinstance(v, str) else (
                      v.get("source") if v.get("type", "bind") == "bind" else None)
                  if not src or not src.startswith("./"):
                      continue
                  rel = os.path.normpath(src[2:])
                  full = f"{stacksdir}/{n}/{rel}"
                  paths = ([os.path.relpath(os.path.join(d, f), f"{stacksdir}/{n}")
                            for d, _, fs in os.walk(full) for f in fs]
                           if os.path.isdir(full) else [rel])
                  for pth in paths:
                      want_cf.setdefault(pth, set()).add(svc)
          have_cf = {f["path"]: f for f in c.get("config_files", []) if f["path"] not in secret_paths}
          for pth in sorted(set(want_cf) - set(have_cf)):
              errs.append(f"{n}: {pth} is bind-mounted by {sorted(want_cf[pth])} but not in "
                          f"config_files — add {{ path = \"{pth}\", services = "
                          f"{json.dumps(sorted(want_cf[pth]))}, requires = \"Restart\" }}")
          for pth in sorted(set(have_cf) - set(want_cf)):
              errs.append(f"{n}: config_files tracks {pth}, which nothing bind-mounts")
          for pth in sorted(set(want_cf) & set(have_cf)):
              f = have_cf[pth]
              if f.get("requires") != "Restart" or sorted(f.get("services", [])) != sorted(want_cf[pth]):
                  errs.append(f"{n}: {pth} must be requires = \"Restart\" with services = "
                              f"{json.dumps(sorted(want_cf[pth]))}")

          # Komodo runs that Restart only when such files are ALL that changed:
          # any Redeploy change (compose.yaml, the ciphertext) makes it a full
          # deploy, and `up -d` leaves an unchanged container on the old inode.
          # So the post-deploy hook, run by Periphery after every successful
          # `up -d`, restarts every long-running consumer. A one-shot
          # (restart: "no") is left out: `up -d` starts an exited container
          # again, which re-binds, and a second run would race its dependents.
          svcs = comp.get("services") or {}
          oneshot = lambda sd: sd.get("restart") in ("no", False)
          consumers = set().union(*want_cf.values())
          for svc in sorted(consumers):
              if "restart" not in svcs[svc]:
                  errs.append(f"{n}: {svc} bind-mounts a repo file but declares no restart "
                              f"policy — the post-deploy hook needs to know whether it is a "
                              f"one-shot (restart: \"no\")")
          hook = sorted(s for s in consumers if "restart" in svcs[s] and not oneshot(svcs[s]))
          want_pd = {"command": f"docker compose -p {n} restart {' '.join(hook)}"} if hook else None
          if c.get("post_deploy") != want_pd:
              errs.append(f"{n}: " + (
                  f"set post_deploy = {{ command = \"{want_pd['command']}\" }} — the "
                  f"long-running services that bind-mount a repo file" if want_pd else
                  "post_deploy is set, but no long-running service bind-mounts a repo file"))
          # An init that `up -d` started against a hook-restarted service is
          # still running when the hook fires; restart: true on that
          # dependency makes compose re-run it once the service is back.
          for svc, sd in sorted(svcs.items()):
              if not oneshot(sd):
                  continue
              deps = sd.get("depends_on") or {}
              if isinstance(deps, list):
                  deps = {d: {} for d in deps}
              for d in sorted(set(deps) & set(hook)):
                  if (deps[d] or {}).get("restart") is not True:
                      errs.append(f"{n}: one-shot {svc} depends on {d}, which the post-deploy "
                                  f"hook restarts — give that depends_on entry restart: true")

      syncs = {s["name"]: s for s in fleet.get("resource_sync", [])}
      procs = {p["name"]: p for p in fleet.get("procedure", [])}
      if list(syncs) != ["fleet"] or list(procs) != ["apply"] or set(fleet) != {"resource_sync", "procedure"}:
          errs.append("komodo/fleet.toml must declare exactly the `fleet` sync and the `apply` "
                      "procedure (komodo-sync-bootstrap applies those two, nothing else)")
      f = syncs.get("fleet", {}).get("config", {})
      if (f.get("resource_path") != ["komodo/sync"] or f.get("webhook_enabled", True)
              or f.get("match_tags") != ["gitops"] or f.get("delete") is not True):
          errs.append("fleet.toml: the `fleet` sync must read resource_path ['komodo/sync'] "
                      "with match_tags ['gitops'] and delete = true, and keep its own webhook off")
      ap = procs.get("apply", {}).get("config", {})
      stages = [[e["execution"]["type"] for e in st.get("executions", [])]
                for st in ap.get("stage", [])]
      if not ap.get("webhook_enabled") or stages != [["RunSync"], ["BatchDeployStackIfChanged"]]:
          errs.append(f"fleet.toml: `apply` must be webhook-enabled and run RunSync "
                      f"then BatchDeployStackIfChanged (got {stages})")

      # Every stack targets the Server Core creates on first start, which is
      # also the name Periphery connects as.
      compose = open("${repo + "/komodo/compose.yaml"}").read()
      first = re.search(r"KOMODO_FIRST_SERVER_NAME:\s*(\S+)", compose)
      peer = re.search(r"PERIPHERY_CONNECT_AS:\s*(\S+)", compose)
      first, peer = (first and first.group(1)), (peer and peer.group(1))
      if first != fixed["server"] or peer != fixed["server"]:
          errs.append(f"komodo/compose.yaml: KOMODO_FIRST_SERVER_NAME ({first!r}) and "
                      f"PERIPHERY_CONNECT_AS ({peer!r}) must both be {fixed['server']!r}")

      if errs:
          print("komodo sync problems:", file=sys.stderr)
          for e in errs:
              print("  - " + e, file=sys.stderr)
          sys.exit(1)
      print(f"komodo sync OK ({len(want)} stacks declared, apply = sync then deploy-if-changed)")
      PY
    '';

  # run.sh's named-suite case arm and default.nix's `suites` are hand-mirrored:
  # a suite in one only is either unreachable or a bare attribute error.
  run-sh-suite-parity =
    mkLint "run-sh-suite-parity" ''
      ${py} - <<'PY'
      import json, re, sys

      text = open("${repo + "/tests/run.sh"}").read()
      m = re.search(r"^\s*(vps \|[^)]*)\)", text, re.M)
      if not m:
          print("could not find the named-suite case arm in tests/run.sh "
                "(expected an arm starting with 'vps |')", file=sys.stderr)
          sys.exit(1)
      in_runsh = {t.strip() for t in m.group(1).split("|")}
      suites = set(json.loads(${builtins.toJSON (builtins.toJSON suiteNames)}))

      errs = []
      for s in sorted(suites - in_runsh):
          errs.append(f"suite '{s}' exists in tests/default.nix but run.sh "
                      f"cannot reach it — add it to the case arm and the "
                      f"usage block")
      for s in sorted(in_runsh - suites):
          errs.append(f"run.sh names '{s}' but tests/default.nix has no such "
                      f"suite — the target fails at build time")
      if errs:
          print("run.sh <-> suites drift:", file=sys.stderr)
          for e in errs:
              print("  - " + e, file=sys.stderr)
          sys.exit(1)
      print(f"run.sh suite parity OK ({len(suites)} named targets)")
      PY
    '';
}
