# product

The Product `github.com/lioramilbaum/product`: a signed component that references the released application `github.com/lioramilbaum/application` 0.1.0 by digest, and carries the target environment capability contract it needs.

Start with [docs/product.md](docs/product.md). To cut or verify a release, read [docs/releases.md](docs/releases.md). In short, in the devcontainer built from `.devcontainer/`:

```sh
make application build sign package
make lint test
```

The Product is stand-alone: it reads the application's published release from its OCI repository and never reads the application's source. Nothing needs a checkout of the application repository.
