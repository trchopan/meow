SHELL := /bin/sh

.PHONY: fmt lint test build check dev-smoke app test-app run-app install-app

fmt:
	cargo fmt --all

lint:
	cargo clippy --all-targets -- -D warnings

test:
	cargo test

build:
	cargo build

check:
	cargo fmt --check
	cargo clippy --all-targets -- -D warnings
	cargo test
	cargo build

dev-smoke:
	cargo run -- dev-smoke --duration-secs 5

test-app:
	swift test --package-path macos

app:
	cargo build --release
	swift build -c release --package-path macos
	sh ./scripts/bundle-macos-app.sh

run-app: app
	open target/release/bundle/Meow.app

install-app: app
	mkdir -p "$(HOME)/Applications"
	rm -rf "$(HOME)/Applications/Meow.app"
	cp -R target/release/bundle/Meow.app "$(HOME)/Applications/Meow.app"
	@echo "Installed to $(HOME)/Applications/Meow.app"
