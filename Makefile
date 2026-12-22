SDK      := $(shell xcrun --sdk macosx --show-sdk-path)
CC       := $(shell xcrun -f clang)
OUT      := build/libpicofix.dylib
SRC      := src/picofix.m
ARCH     ?= arm64

CFLAGS   := -dynamiclib -O2 -fobjc-arc -Wall -Wextra -arch $(ARCH) -isysroot $(SDK)
FRAMEWORKS := \
	-framework Foundation \
	-framework Metal \
	-framework ScreenCaptureKit \
	-framework CoreFoundation \
	-framework CoreGraphics \
	-framework CoreMedia \
	-framework CoreVideo \
	-framework VideoToolbox

.PHONY: all clean sign

all: $(OUT)

$(OUT): $(SRC)
	@mkdir -p build
	$(CC) $(CFLAGS) $(FRAMEWORKS) $(SRC) -o $(OUT)
	codesign -f -s - $(OUT)

clean:
	rm -rf build
