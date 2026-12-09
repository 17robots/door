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

verify: vet test release
    ./scripts/smoke.sh ./build/door
