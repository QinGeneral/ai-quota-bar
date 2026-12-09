APP := QuotaBar.app
BIN := $(APP)/Contents/MacOS/QuotaBar
SOURCES := Sources/decrypt.c Sources/Models.swift Sources/Service.swift Sources/App.swift Sources/SelfTest.swift
ICONS := $(wildcard Resources/Icons/*.png)
INSTALL := $(HOME)/Applications/QuotaBar.app
ARCH := $(shell uname -m)
# 固定用同一张开发证书。临时签名每次编译都会换成新的 cdhash，钥匙串会把应用当成另一个程序。
SIGN_ID := $(shell security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(Apple Development:[^"]*\)".*/\1/p' | head -n 1)
ifeq ($(strip $(SIGN_ID)),)
SIGN_ID := -
endif

.PHONY: all test install open clean

all: $(BIN)

$(BIN): $(SOURCES) $(ICONS) Info.plist Sources/Bridging.h
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources/Icons
	cp Info.plist $(APP)/Contents/Info.plist
	cp Resources/Icons/*.png $(APP)/Contents/Resources/Icons/
	swiftc -swift-version 5 -O -parse-as-library -target $(ARCH)-apple-macosx13.0 \
		-I Sources -import-objc-header Sources/Bridging.h \
		-framework AppKit -framework CFNetwork -framework Security -framework ServiceManagement -lsqlite3 \
		-o $(BIN) $(SOURCES)
	codesign --force --sign "$(SIGN_ID)" $(APP)

test: $(BIN)
	$(BIN) --self-test

install: test
	mkdir -p "$(HOME)/Applications"
	-killall QuotaBar 2>/dev/null || true
	rm -rf "$(INSTALL)"
	cp -R $(APP) "$(INSTALL)"
	xattr -cr "$(INSTALL)"
	codesign --force --sign "$(SIGN_ID)" "$(INSTALL)"
	env -u http_proxy -u https_proxy -u all_proxy -u no_proxy -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY -u NO_PROXY -u SSL_CERT_FILE -u SSL_CERT_DIR -u NODE_EXTRA_CA_CERTS -u REQUESTS_CA_BUNDLE -u CURL_CA_BUNDLE open "$(INSTALL)"

open: $(BIN)
	open $(APP)

clean:
	rm -rf $(APP)
