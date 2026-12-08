#!/usr/bin/env bash
# Run locally with an authenticated GitHub CLI, never on a production VPS.
set -Eeuo pipefail
umask 077
old=fLex0id/trusttunnel-gateway
new=fLex0id/hytr
run=48129572018
tested=b3eb07414546d24a035cf27d23eaec794d4c79d0
source_sha=b3eb07414546d24a035cf27d23eaec794d4c79d0
for cmd in git gh tar; do command -v "$cmd" >/dev/null || { echo "Не установлен $cmd" >&2; exit 1; }; done
gh auth status
[[ $(gh run view "$run" -R "$old" --json headSha --jq .headSha) == "$tested" ]]
[[ $(gh run view "$run" -R "$old" --json conclusion --jq .conclusion) == success ]] || { echo "CI ещё не подтвердил кандидата. Репозиторий не создан." >&2; exit 1; }
if gh repo view "$new" >/dev/null 2>&1; then echo "Репозиторий $new уже существует. Ничего не перезаписываем." >&2; exit 1; fi
work=$(mktemp -d)
trap 'echo "Рабочие файлы сохранены: $work"' EXIT
git clone --branch hytr-next-0.2.3 --single-branch "https://github.com/$old.git" "$work/source"
git -C "$work/source" diff --exit-code "$tested" "$source_sha" -- src hyt hytr tests tools/hytr-uninstall.sh .github/workflows/hytr-alpha.yml
mkdir "$work/new"
git -C "$work/source" archive "$source_sha" LICENSE src hyt hytr tests tools/hytr-uninstall.sh .github/workflows/hytr-alpha.yml .github/workflows/hytr-publish.yml | tar -xf - -C "$work/new"
rm -f "$work/new/hytr/hytr.sh" "$work/new/hytr/hytr.sh.sha256" "$work/new/hytr/transport.py" "$work/new/hytr/test_transport.py"
cp "$work/new/hytr/README.md" "$work/new/README.md"
printf "/dist/\n__pycache__/\n*.pyc\n" >"$work/new/.gitignore"
git -C "$work/new" init -b main
git -C "$work/new" add .
git -C "$work/new" commit -m "Initial independent HYTR 0.2.3 source and release pipeline"
gh repo create "$new" --public --source "$work/new" --remote origin --push
echo "Новый репозиторий создан. Проверяйте CI: https://github.com/$new/actions"
echo "Публикация релиза разрешена только после успешных тестов в новом репозитории."
echo "Старый репозиторий и его релизы не изменены."
