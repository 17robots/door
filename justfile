set shell := ["bash", "-euo", "pipefail", "-c"]
dyn := env('DYN', 'mise exec -- dyn')

deps:
    {{dyn}} get

check:
    {{dyn}} check .

vet:
    {{dyn}} vet .

test:
    {{dyn}} test core

build:
    mkdir -p build
    {{dyn}} build . --output build/door

release:
    mkdir -p build
    {{dyn}} build . --release --output build/door

fmt:
    {{dyn}} fmt .

verify: vet test release
    ./scripts/smoke.sh ./build/door
