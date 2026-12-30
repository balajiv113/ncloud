# Working on nCloud

- Read [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md) before changing code and
  [docs/RELEASE.md](docs/RELEASE.md) before anything about versions or stores.
- When users will notice a change, update `WHATS_NEW.md` in the same pull request,
  then run `python3 tool/whats_new.py`.
- Merging to `main` sends a beta to public testers on both stores. Write pull request
  titles for them.
- Release only through **Actions → Publish to stores**, and only when the owner asks.
  Never create `vX.Y.Z` tags or edit the version by hand.
- This repository is public. Never commit credentials, demo server addresses or
  personal photos.
