# Argo CD

`swntq.yaml` defines an AppProject that may deploy only SWNTQ's chart into the `swntq` namespace, and one
Application per site. Argo CD reads the chart from this repository and your site values from your private config
repository (never this one: it holds addresses and digests). Sync is manual for production: a person presses Sync
after reviewing the diff, and the release images must be signed (the chart's Kyverno policy checks it).
