set shell := ["bash", "-euo", "pipefail", "-c"]
dyn := env('DYN', 'mise exec -- dyn')
dcf := env('DCF', 'mise exec -- dcf')

deps:
    {{dyn}} get

check:
    {{dyn}} check .

vet:
    {{dyn}} vet .

test:
    {{dyn}} test core

# Validate the DCF config schema
schemas:
    {{dcf}} schema schemas/config.schema.dcf

build:
    mkdir -p build
    {{dyn}} build . --output build/door

release:
    mkdir -p build
    {{dyn}} build . --release --output build/door

fmt:
    {{dyn}} fmt .

site:
    mkdir -p build
    {{dyn}} build site --release --output build/door-site
    ./build/door-site . build/site

# Live end-to-end suite against the release binary (scripts/smoke.sh, helpers in scripts/smoke_lib.py)
smoke: release
    ./scripts/smoke.sh ./build/door

verify: vet test smoke
