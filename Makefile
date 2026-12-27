push = sh scripts/flutter_build_with_push.sh --local

.PHONY: help android appbundle ios run-android run-ios
help:
	@echo 'make android | appbundle | ios | run-android DEVICE=id | run-ios DEVICE=id'

android:
	$(push) android build apk --release $(ARGS)
	
apk:
	$(push) android build apk --release $(ARGS)

appbundle:
	$(push) android build appbundle --release $(ARGS)

ios:
	$(push) ios build ipa --release $(ARGS)

run-android run-ios:
	@test -n "$(DEVICE)" || { echo 'Specify DEVICE=<device-id>'; exit 2; }
	$(push) $(@:run-%=%) run -d "$(DEVICE)" $(ARGS)
