#!/usr/bin/env bash
# Zet de ZAD-dienst `health-check` op de zes componenten van de peer moza.
#
# Zonder die dienst controleert ZAD een component met een kale TCP-connect op zijn eerste poort. Bij
# manager, inway, outway en txlog is dat de TLS-listener op 8443, en elke connect zonder handshake
# laat daar om de paar seconden `http: TLS handshake error ... EOF` in de log achter. Een open poort
# zegt bovendien niets over de gezondheid. De FSC-images bedienen /health/live en /health/ready op
# hun MONITORING_ADDRESS (manager 8080, de rest 8081, zie upsert-peer.sh); daar wijst de probe heen.
#
# Liveness staat op /health/live en NOOIT op /health/ready: anders herstart ZAD een component dat
# alleen zijn txlog of database kwijt is, en veroorzaakt de probe de storing die hij moest zien.
#
# Gemeten in moza-poc-fbs-berichtenbox (demo/environment/zad-demo/gezondheidscontrole.sh):
# - de dienst slaat ook aan op een bestaand component, zonder hercreatie; cert-bijlagen blijven staan;
# - ZAD rendert een probe op een poort die niet in `ports` staat, dus 8080/8081 hoeven er niet in;
# - `service config set` schrijft het hele document; vandaar `--yes` en alle velden per regel.
#
# Draai vanuit een map waar `.env.zadctl` een token voor project mfp-z64 heeft (zie de zadctl-docs).
# Niet tijdens een lopende uitrol: OM vergrendelt per project.
#
# Usage:
#   deploy/zad/gezondheidscontrole.sh plan    # toont de commando's, wijzigt niets
#   deploy/zad/gezondheidscontrole.sh apply   # bindt en stelt in, daarna één refresh van fsc-moza
set -euo pipefail

MODE="${1:?usage: gezondheidscontrole.sh <plan|apply>}"
PROJECT="${ZAD_PROJECT:-mfp-z64}"
DEPLOYMENT="${ZAD_DEPLOYMENT:-fsc-moza}"
case "${MODE}" in plan|apply) ;; *) echo "mode = plan | apply" >&2; exit 2 ;; esac

# component|scheme|poort|liveness|readiness — poorten sporen met MONITORING_ADDRESS in upsert-peer.sh.
REGELS=(
  "moza-fscmgr|http|8080|/health/live|/health/ready"
  "moza-fscctl|http|8081|/health/live|/health/ready"
  "moza-fscinway|http|8081|/health/live|/health/ready"
  "moza-fscoutway|http|8081|/health/live|/health/ready"
  "moza-fsctxlog|http|8081|/health/live|/health/ready"
  "moza-fscpg|tcp|5432||"
)

ZAD=(zadctl --strict --no-rollout -p "${PROJECT}")

voer_uit() {
  if [ "${MODE}" = plan ]; then
    printf ' '; printf ' %q' "$@"; echo
  else
    "$@"
  fi
}

for regel in "${REGELS[@]}"; do
  IFS='|' read -r component scheme poort liveness readiness <<<"${regel}"
  instelling=(--set "scheme=${scheme}" --set "port=${poort}")
  [ -n "${liveness}" ] && instelling+=(--set "liveness-path=${liveness}" --set "readiness-path=${readiness}")

  echo "== ${component}: ${scheme}:${poort} ${liveness:+live=${liveness} ready=${readiness}}"

  # `service assign` is idempotent, maar meldt "already exists on the project" met exit 1 zodra
  # de dienst op projectniveau al geselecteerd is. Dat is geen fout.
  if [ "${MODE}" = apply ]; then
    status=0
    uitvoer="$("${ZAD[@]}" service assign health-check -c "${component}" 2>&1)" || status=$?
    [ -z "${uitvoer}" ] || printf '%s\n' "${uitvoer}"
    if [ "${status}" -ne 0 ] && [[ "${uitvoer}" != *"already exists on the project"* ]]; then
      echo "FOUT: health-check binden aan ${component} mislukte (exit ${status})" >&2
      exit "${status}"
    fi
  else
    voer_uit "${ZAD[@]}" service assign health-check -c "${component}"
  fi
  voer_uit "${ZAD[@]}" service config set health-check -c "${component}" --yes "${instelling[@]}"
done

echo "== uitrollen"
voer_uit zadctl --strict -p "${PROJECT}" deployment refresh "${DEPLOYMENT}"

if [ "${MODE}" = apply ]; then
  echo "Klaar. Controleer dat de TLS-handshake-fouten uit de logs verdwenen zijn, bv.:"
  echo "  zadctl logs ${DEPLOYMENT} -c moza-fscmgr --tail 200 | grep -c 'TLS handshake error'"
fi
