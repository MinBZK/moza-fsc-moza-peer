#!/usr/bin/env bash
# Zet de beheer-UI van moza-fscctl achter de ZAD-dienst `authorization-wall`, en toetst dat.
#
# De controller draait met AUTHN_TYPE=none (zie upsert-peer.sh): wie de UI bereikt is beheerder en
# kan diensten publiceren, contracten tekenen en intrekken. De UI luistert op ports[0] en komt dus op
# de publieke ingress zodra moza-fscctl een "Publicatie op het web" krijgt. Niets in ZAD houdt die
# publicatie tegen, dus de afscherming moet er vóór die tijd staan:
#
#   1. `keycloak` krijgt een `restrict-access`-blok (authorization-wall eist dat). Met BEHEER_ROL
#      gezet mag alleen wie die Keycloak-realm-rol heeft binnen; zonder is het "ingelogd met een
#      rijksaccount". Keycloak kent alleen een projectlaag, maar in mfp-z64 staat niets anders
#      achter de muur, dus een rol raakt hier niemand anders.
#   2. `authorization-wall` én `keycloak` op moza-fscctl. Beide: zonder `keycloak` op het component
#      rendert OM geen oauth2-proxy en staat de UI open, ook al draagt hij de muur-dienst
#      (gemeten in moza-poc-fbs-berichtenbox, zad-demo/README.md hoofdstuk 10).
#
# De muur geeft de controller geen eigen identiteit: achter de proxy blijft elke bezoeker `admin`
# voor OpenFSC. De OIDC-modus van OpenFSC zou dat wel doen; dat is een vervolgstap.
#
# Draai vanuit een map waar `.env.zadctl` een token voor project mfp-z64 heeft.
#
# Usage:
#   deploy/zad/beheertoegang.sh plan                     # toont de commando's, wijzigt niets
#   BEHEER_ROL=<rol> deploy/zad/beheertoegang.sh apply   # bindt de muur en rolt uit
#   deploy/zad/beheertoegang.sh check                    # leest de bindingen en probeert de UI anoniem
set -euo pipefail

MODE="${1:?usage: beheertoegang.sh <plan|apply|check>}"
PROJECT="${ZAD_PROJECT:-mfp-z64}"
DEPLOYMENT="${ZAD_DEPLOYMENT:-fsc-moza}"
BASE_DOMAIN="${ZAD_BASE_DOMAIN:-rig.prd1.gn2.quattro.rijksapps.nl}"
COMPONENT="moza-fscctl"
UI_URL="https://${COMPONENT}-${DEPLOYMENT}-${PROJECT}.${BASE_DOMAIN}/"
BEHEER_ROL="${BEHEER_ROL:-}"
case "${MODE}" in plan|apply|check) ;; *) echo "mode = plan | apply | check" >&2; exit 2 ;; esac

ZAD=(zadctl --strict -p "${PROJECT}")

if [ -n "${BEHEER_ROL}" ]; then
  RESTRICT=(--set "restrict-access.enabled=true" --set "restrict-access.realm-role=${BEHEER_ROL}")
else
  RESTRICT=(--set "restrict-access.enabled=false")
fi

# Leest de diensten op moza-fscctl; exit 0 alleen als keycloak én authorization-wall er staan.
bindingen_ok() {
  local diensten
  diensten="$("${ZAD[@]}" -o json component list \
    | jq -r --arg c "${COMPONENT}" '.[] | select(.component==$c) | .services[]? | (.name? // .)')"
  echo "diensten op ${COMPONENT}: $(printf '%s ' ${diensten:-<geen>})"
  grep -qx 'keycloak' <<<"${diensten}" && grep -qx 'authorization-wall' <<<"${diensten}"
}

# Anonieme aanvraag op de UI, met redirects gevolgd. Een redirect alléén zegt niets: de controller
# stuurt `/` zelf door naar `/directory` (307). Wat telt is waar je eindigt:
#   - op de Keycloak-host (of 401/403)       -> de muur vraagt om login;
#   - 404/503 op de eigen host                -> (nog) niet gepubliceerd;
#   - 200 op de eigen host                    -> open beheer-UI.
ui_anoniem() {
  local uit code eind
  uit="$(curl -sS -L --max-redirs 5 -o /dev/null -w '%{http_code} %{url_effective}' --max-time 15 "${UI_URL}" || true)"
  code="${uit%% *}"; eind="${uit#* }"
  case "${eind}" in
    https://"${COMPONENT}"-*) ;;
    *) echo "OK  ${UI_URL} -> ${code} op ${eind%%\?*} (muur vraagt om login)"; return 0 ;;
  esac
  case "${code}" in
    200)     echo "FOUT: ${UI_URL} -> 200 op ${eind} zonder login — de beheer-UI staat open." >&2; return 1 ;;
    401|403) echo "OK  ${UI_URL} -> ${code} (muur weigert)" ;;
    404|503) echo "OK  ${UI_URL} -> ${code} (niet gepubliceerd)" ;;
    *)       echo "LET OP: ${UI_URL} -> ${code:-geen antwoord} op ${eind}; controleer met de hand." >&2; return 1 ;;
  esac
}

case "${MODE}" in
  plan)
    [ -n "${BEHEER_ROL}" ] || echo "LET OP: geen BEHEER_ROL — iedere rijksaccount komt binnen." >&2
    printf '  %s\n' \
      "$(printf '%q ' "${ZAD[@]}" --no-rollout service config set keycloak --yes "${RESTRICT[@]}")" \
      "$(printf '%q ' "${ZAD[@]}" --no-rollout service assign authorization-wall -c "${COMPONENT}")" \
      "$(printf '%q ' "${ZAD[@]}" --no-rollout service assign keycloak -c "${COMPONENT}")" \
      "$(printf '%q ' "${ZAD[@]}" deployment refresh "${DEPLOYMENT}")"
    ;;
  apply)
    [ -n "${BEHEER_ROL}" ] || echo "LET OP: geen BEHEER_ROL — iedere rijksaccount komt binnen." >&2
    # restrict-access vóór de bindingen: authorization-wall weigert een keycloak zonder dat blok.
    "${ZAD[@]}" --no-rollout service config set keycloak --yes "${RESTRICT[@]}"
    for dienst in authorization-wall keycloak; do
      status=0
      uitvoer="$("${ZAD[@]}" --no-rollout service assign "${dienst}" -c "${COMPONENT}" 2>&1)" || status=$?
      [ -z "${uitvoer}" ] || printf '%s\n' "${uitvoer}"
      if [ "${status}" -ne 0 ] && [[ "${uitvoer}" != *"already exists"* ]]; then
        echo "FOUT: ${dienst} binden aan ${COMPONENT} mislukte (exit ${status})" >&2
        exit "${status}"
      fi
    done
    bindingen_ok || { echo "FOUT: bindingen onvolledig; niet uitgerold." >&2; exit 1; }
    "${ZAD[@]}" deployment refresh "${DEPLOYMENT}"
    ui_anoniem
    ;;
  check)
    fout=0
    bindingen_ok || { echo "FOUT: ${COMPONENT} mist keycloak en/of authorization-wall." >&2; fout=1; }
    ui_anoniem || fout=1
    exit "${fout}"
    ;;
esac
