#!/bin/bash
# Vérifie origin/main de chaque dépôt FUnTiDES et met à jour la branche de travail avec les
# pull requests fusionnées depuis. Les dépôts sont cherchés à côté de FUnTiDES-TPL (dossier parent,
# ou FUNTIDES_DIR s'il est défini) ; le script peut être appelé par un lien symbolique.
#
# Usage (depuis n'importe où) :
#   ./update_branches.sh              # vérification seule : PR de main absentes de chaque branche de travail
#   ./update_branches.sh --update     # fusionne origin/main dans chaque branche de travail (merge local)
#   ./update_branches.sh --update --push   # puis pousse chaque branche mise à jour sur sa branche distante
#   ./update_branches.sh --update FUnTiDES FUnTiDES-App   # seulement ces dépôts
#
# Pour chaque dépôt :
#   1. git fetch origin ; la branche locale main suit origin/main (avance rapide seulement) ;
#   2. liste les PR de origin/main absentes de la branche de travail (numéro, titre, auteur) ;
#   3. avec --update : si la branche de travail est la branche courante, sans modification suivie, sans
#      merge ou rebase en cours et pas en retard sur sa branche distante, fusionne origin/main. En cas de
#      conflit, le merge est annulé (git merge --abort) et les fichiers en conflit sont listés : rien
#      n'est laissé à moitié fait ;
#   4. avec --push : pousse la branche fusionnée sur sa branche distante (git push, avance rapide).
#
# Le script ne compile ni ne teste rien : après une mise à jour, recompiler et lancer les tests
# (voir installation-workflow.md), en particulier ctest sur FUnTiDES/build-nouvm (GPU sans UVM).
# Code de retour : 0 si tout est à jour ou mis à jour, 1 si un dépôt reste en retard ou en erreur.

set -u

# Dépôt et branche de travail (modifier ici si une branche de travail change).
REPOS=(
  "FUnTiDES:dev-2d"
  "FUnTiDES-App:makutu"
  "FUnTiDES-TPL:dev"
  "FUnTiDES-examples:main"
)

SCRIPT="$(readlink -f "${BASH_SOURCE[0]}")"
ROOT="${FUNTIDES_DIR:-$(cd "$(dirname "$SCRIPT")/../.." && pwd)}"
UPDATE=0
PUSH=0
ONLY=()
for arg in "$@"; do
  case "$arg" in
    --update) UPDATE=1 ;;
    --push) PUSH=1 ;;
    -h|--help) sed -n '2,/^$/p' "$SCRIPT" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) echo "Option inconnue : $arg (voir --help)" >&2; exit 2 ;;
    *) ONLY+=("$arg") ;;
  esac
done
if [ "$PUSH" = 1 ] && [ "$UPDATE" = 0 ]; then
  echo "--push demande --update" >&2
  exit 2
fi

status=0
summary=()

# Numéro, titre et auteur des PR (ou des commits directs) de origin/main absents de $1.
list_missing() {
  local repo=$1 branch=$2 line sha subject pr title author
  git -C "$repo" log --first-parent --format='%h%x09%s%x09%an' "$branch..origin/main" | while IFS=$'\t' read -r sha subject author; do
    pr=$(sed -nE 's/^Merge pull request #([0-9]+).*/\1/p; s/.*\(#([0-9]+)\)$/\1/p' <<<"$subject" | head -1)
    if [ -n "$pr" ]; then
      title=$subject
      # Les commits "Merge pull request #N from ..." portent le titre de la PR dans leur corps.
      case "$subject" in Merge\ pull\ request*) title=$(git -C "$repo" log -1 --format='%b' "$sha" | sed -n '1p') ;; esac
      title=${title% (#$pr)}
      printf '    #%-5s %s  (%s, %s)\n' "$pr" "${title:-$subject}" "$author" "$sha"
    else
      printf '    %-6s %s  (%s, commit direct)\n' "$sha" "$subject" "$author"
    fi
  done
}

for entry in "${REPOS[@]}"; do
  name=${entry%%:*}
  branch=${entry#*:}
  if [ ${#ONLY[@]} -gt 0 ] && [[ ! " ${ONLY[*]} " == *" $name "* ]]; then continue; fi
  repo="$ROOT/$name"
  echo "== $name ($branch)"
  if [ ! -d "$repo/.git" ]; then
    echo "   absent, ignoré"; summary+=("$name : absent"); continue
  fi
  if ! git -C "$repo" fetch --quiet --prune origin; then
    echo "   git fetch a échoué"; summary+=("$name : fetch en erreur"); status=1; continue
  fi
  if ! git -C "$repo" rev-parse --verify --quiet origin/main >/dev/null; then
    echo "   pas de branche main sur origin, rien à vérifier"; summary+=("$name : pas de main"); continue
  fi
  if ! git -C "$repo" rev-parse --verify --quiet "refs/heads/$branch" >/dev/null; then
    echo "   branche locale $branch absente"; summary+=("$name : $branch absente"); status=1; continue
  fi

  # Branche locale main : avance rapide sur origin/main, sauf si elle a des commits propres.
  current=$(git -C "$repo" symbolic-ref --quiet --short HEAD || echo "(détaché)")
  if git -C "$repo" rev-parse --verify --quiet refs/heads/main >/dev/null && [ "$current" != main ]; then
    if git -C "$repo" merge-base --is-ancestor main origin/main; then
      git -C "$repo" update-ref refs/heads/main origin/main
    else
      echo "   attention : main locale a des commits absents de origin/main, laissée telle quelle"
    fi
  fi

  # PR fusionnées (ou commits directs) sur main : premier parent seulement
  missing=$(git -C "$repo" rev-list --count --first-parent "$branch..origin/main")
  upstream=$(git -C "$repo" rev-parse --abbrev-ref --symbolic-full-name "$branch@{u}" 2>/dev/null || true)
  behind_upstream=0
  [ -n "$upstream" ] && behind_upstream=$(git -C "$repo" rev-list --count "$branch..$upstream")
  if [ "$missing" = 0 ]; then
    echo "   à jour avec origin/main ($(git -C "$repo" log -1 --format='%h %s' origin/main | cut -c1-90))"
    summary+=("$name : à jour")
    continue
  fi
  echo "   $missing PR ou commit(s) de origin/main absents de $branch :"
  list_missing "$repo" "$branch"

  if [ "$UPDATE" = 0 ]; then
    summary+=("$name : en retard sur main ($missing PR ou commits)"); status=1; continue
  fi

  # Conditions de la fusion
  reason=""
  gitdir=$(git -C "$repo" rev-parse --absolute-git-dir)
  if [ "$current" != "$branch" ]; then
    reason="la branche courante est $current, pas $branch"
  elif [ -e "$gitdir/MERGE_HEAD" ] || [ -d "$gitdir/rebase-merge" ] || [ -d "$gitdir/rebase-apply" ]; then
    reason="un merge ou un rebase est déjà en cours"
  elif ! git -C "$repo" diff --quiet || ! git -C "$repo" diff --cached --quiet; then
    reason="des modifications suivies ne sont pas committées"
  elif [ "$behind_upstream" != 0 ]; then
    reason="$branch est en retard de $behind_upstream commit(s) sur $upstream (faire git pull d'abord)"
  fi
  if [ -n "$reason" ]; then
    echo "   non mis à jour : $reason"
    summary+=("$name : non mis à jour ($reason)"); status=1; continue
  fi

  before=$(git -C "$repo" rev-parse --short HEAD)
  if git -C "$repo" merge --no-edit --quiet -m "Merge branch 'main' into $branch" origin/main >/dev/null 2>&1; then
    echo "   fusionné : $before -> $(git -C "$repo" rev-parse --short HEAD)"
    msg="mis à jour ($missing PR ou commits)"
    if [ "$PUSH" = 1 ]; then
      if [ -z "$upstream" ]; then
        echo "   pas de branche distante suivie, non poussé"; msg="$msg, non poussé"
      elif git -C "$repo" push --quiet origin "$branch:${upstream#origin/}"; then
        echo "   poussé sur $upstream"; msg="$msg, poussé"
      else
        echo "   git push a échoué"; msg="$msg, push en erreur"; status=1
      fi
    fi
    summary+=("$name : $msg")
  else
    conflicts=$(git -C "$repo" diff --name-only --diff-filter=U)
    git -C "$repo" merge --abort 2>/dev/null
    echo "   conflits, merge annulé ($branch inchangée) :"
    sed 's/^/     /' <<<"${conflicts:-    (voir git merge origin/main)}"
    summary+=("$name : conflits, à résoudre à la main"); status=1
  fi
done

echo
echo "Résumé :"
printf '  %s\n' "${summary[@]}"
exit $status
