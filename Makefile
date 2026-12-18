.PHONY: build test app demo

build test app:
	@/bin/bash scripts/build-dev.sh $@

demo: build
	@python3 examples/watch.py --demo
