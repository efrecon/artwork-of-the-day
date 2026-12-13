#!/bin/sh


set -eu
# shellcheck disable=SC3040 # now part of POSIX, but not everywhere yet!
if set -o | grep -q 'pipefail'; then set -o pipefail; fi

# Root directory where this script is located
: "${AIC_ROOTDIR:="$( cd -P -- "$(dirname -- "$(command -v -- "$0")")" && pwd -P )"}"

# Root URL for AIC API and IFFF images
: "${AIC_API:="https://api.artic.edu/api/v1"}"
: "${AIC_IIIF:="https://www.artic.edu/iiif/2"}"

# Seed for the random queries, can be set to a fixed value for reproducibility.
# Set to empty to loop until an image oriented as AIC_ORIENTATION is found.
: "${AIC_SEED=""}"

# Target resolution for the image.
: "${AIC_RESOLUTION:="1920x1080"}"

# Maximum size for the requested image, this is to respect API requirements.
: "${AIC_MAX_SIZE:=1686}"

# Query to perform
: "${AIC_QUERY:="$AIC_ROOTDIR/queries/random-oil-painting.json"}"

# Name of the User-Agent header to identify the script to the API, can be set to a custom value or left empty to disable it
: "${AIC_USER_AGENT:="artwork-of-the-day/1.0 (https://github.com/efrecon/artwork-of-the-day)"}"

# Annotate the image with title, date and artist using ImageMagick if available, can be disabled with -b option
: "${AIC_ANNOTATE:="1"}"

# Background color for centering canvas. When non-empty, the downloaded image
# will be centered on a canvas of this color at the exact AIC_RESOLUTION.
: "${AIC_BACKGROUND:=""}"

# How to run image magick convert, empty to auto-detect, "-" to disable.
: "${AIC_MAGICK:=""}"

# Verbosity level, can be increased with -v option
: "${AIC_VERBOSE:=0}"

# Maximum number of retries when looping for orientation, 0 or lower to retry indefinitely
: "${AIC_RETRY_MAX:=20}"

# Maximum backoff in seconds between retries when looping
: "${AIC_RETRY_BACKOFF:=15}"

usage() {
  # This uses the comments behind the options to show the help. Not extremely
  # correct, but effective and simple.
  echo "$0 picks an artwork per day from the Art Institute of Chicago" && \
    grep "[[:space:]].)[[:space:]][[:space:]]*#" "$0" |
    sed 's/#//' |
    sed -E 's/([a-zA-Z-])\)/-\1/'
  printf \\nEnvironment:\\n
  set | grep '^AIC_' | sed 's/^AIC_/    AIC_/g'
  exit "${1:-0}"
}

# Parse named arguments using getopts
while getopts ":B:bn:q:r:s:vh-" opt; do
  case "$opt" in
    B) # Background color for centering canvas. When set, the image is centered on a canvas of this color at the requested resolution
      AIC_BACKGROUND=$OPTARG;;
    b) # Do not annotate the image with title, date and artist using ImageMagick if available
      AIC_ANNOTATE="0";;
    n) # Maximum number of retries when looping for orientation, 0 or lower to retry indefinitely. Default is 20
      AIC_RETRY_MAX=$OPTARG;;
    r) # Resolution of the target image, this will drive the orientation to loop through when the seed is not set. Default is 1920x1080
      AIC_RESOLUTION=$OPTARG;;
    q) # Query to perform, default is queries/random-oil-painting.json
      AIC_QUERY=$OPTARG;;
    s) # Seed for the random queries, empty to loop until a properly oriented image is found
      AIC_SEED=$OPTARG;;
    v) # Increase verbosity each time repeated
      AIC_VERBOSE=$(( AIC_VERBOSE + 1 ));;
    h) # Show this help
      usage 0;;
    -) # Takes name of destination file as argument, empty or "-" means stdout
      break;;
    *)
      usage 1;;
  esac
done
shift $((OPTIND -1))


# PML: Poor Man's Logging on stderr
_log() {
  printf '[%s] [%s] [%s] ' \
    "$(basename "$0")" \
    "${1:-LOG}" \
    "$(date +'%Y%m%d-%H%M%S')" \
    >&2
  shift
  _fmt="$1"
  shift
  # shellcheck disable=SC2059 # ok, we want to use printf format
  printf "${_fmt}\n" "$@" >&2
}
trace() { [ "$AIC_VERBOSE" -ge "2" ] && _log DBG "$@" || true ; }
info() { [ "$AIC_VERBOSE" -ge "1" ] && _log NFO "$@" || true ; }
warn() { _log WRN "$@"; }
error() { _log ERR "$@" && exit 1; }


# Wrapper around curl to add common options. No -f so that we can handle errors
# $@: curl arguments
run_curl() {
  curl \
    --silent \
    --show-error \
    --location \
    --retry 5 \
    --retry-delay 3 \
    --max-time 10 \
      "$@"
}


# Silence the command passed as an argument.
silent() { "$@" >/dev/null 2>&1 </dev/null; }


# Run an ImageMagick convert command on IMG_PATH, writing the result to a temp
# file and replacing IMG_PATH on success. All arguments are passed as ImageMagick
# options/arguments. Returns 1 when ImageMagick is not available.
# Usage: magick_convert [imagemagick args...]
magick_convert() {
  if [ -z "${AIC_MAGICK:-}" ]; then
    if silent command -v magick; then
      AIC_MAGICK="magick"
    elif silent command -v convert; then
      AIC_MAGICK="convert"
    else
      AIC_MAGICK="-"
    fi
  fi

  if [ "$AIC_MAGICK" = "-" ]; then
    return 1
  fi

  _mc_tmp="$(mktemp -u).jpg"
  trace "Running IM: %s %s %s" "$AIC_MAGICK" "$*" "$_mc_tmp"
  if ! "$AIC_MAGICK" "$@" "$_mc_tmp"; then
    rm -f "$_mc_tmp" || true
    return 1
  fi
  mv "$_mc_tmp" "$IMG_PATH"
}


aic_query() {
  _qry=$(sed "s/%SEED%/${AIC_SEED}/g" < "$AIC_QUERY")
  _response=$(mktemp)

  STATUS=$(run_curl \
              --header "Content-Type: application/json; charset=UTF-8" \
              --header "AIC-User-Agent: $AIC_USER_AGENT" \
              --data "$_qry" \
              --write-out '%{http_code}' \
              "${AIC_API}/search" \
              --output "$_response")
  if [ "$STATUS" -ne 200 ]; then
    error "API request failed with status $STATUS"
  fi

  # ARTWORK_ID=$(jq -r '.data[0].id' < "$_response")
  ARTWORK_TITLE=$(jq -r '.data[0].title' < "$_response")
  ARTWORK_DATE=$(jq -r '.data[0].date_display' < "$_response")
  ARTWORK_ARTIST=$(jq -r '.data[0].artist_display' < "$_response")
  ARTWORK_IMAGE_ID=$(jq -r '.data[0].image_id' < "$_response")
  rm -f "$_response"
}


# Increment retry counter, sleep with exponential backoff, exit if max retries exceeded.
_do_retry() {
  _retries=$(( _retries + 1 ))
  if [ "$AIC_RETRY_MAX" -gt 0 ] 2>/dev/null && [ "$_retries" -ge "$AIC_RETRY_MAX" ]; then
    error "Maximum retries (%s) reached without finding a %s image" "$AIC_RETRY_MAX" "$AIC_ORIENTATION"
  fi
  trace "Waiting %ss before retry %s" "$_wait" "$_retries"
  sleep "$_wait"
  _wait=$(( _wait * 2 ))
  if [ "$_wait" -gt "$AIC_RETRY_BACKOFF" ]; then
    _wait="$AIC_RETRY_BACKOFF"
  fi
}


# Verify required commands are available
silent command -v jq || error "jq command not found"



# When AIC_ORIENTATION is empty, derive it from AIC_RESOLUTION (WIDTHxHEIGHT)
if [ -n "$AIC_RESOLUTION" ]; then
  AIC_RESOLUTION_W=$(printf '%s' "${AIC_RESOLUTION%%x*}" | tr -d '[:space:]')
  AIC_RESOLUTION_H=$(printf '%s' "${AIC_RESOLUTION##*x}" | tr -d '[:space:]')
  if [ "$AIC_RESOLUTION_W" -gt "$AIC_RESOLUTION_H" ] 2>/dev/null; then
    AIC_ORIENTATION="landscape"
  elif [ "$AIC_RESOLUTION_H" -gt "$AIC_RESOLUTION_W" ] 2>/dev/null; then
    AIC_ORIENTATION="portrait"
  else
    AIC_ORIENTATION="square"
  fi
  trace "Derived orientation '%s' from resolution %s" "$AIC_ORIENTATION" "$AIC_RESOLUTION"
fi

# When AIC_SEED is empty, loop until we find a properly oriented image
if [ -z "$AIC_SEED" ]; then
  _retries=0
  _wait=1
  while true; do
    # Generate a new random seed on each iteration when looping for landscape
    AIC_SEED=$(awk 'BEGIN {srand(); print int(rand()*32768)}')
    trace "Trying with seed %s" "$AIC_SEED"

    aic_query

    # Skip artworks with no image
    if [ -z "$ARTWORK_IMAGE_ID" ] || [ "$ARTWORK_IMAGE_ID" = "null" ]; then
      info "Skipping %s: no image available" "$ARTWORK_TITLE"
      _do_retry
      continue
    fi

    # When looping for landscape, check orientation via IIIF before downloading
    _iiif_info=$(run_curl \
                    --header "AIC-User-Agent: $AIC_USER_AGENT" \
                    "${AIC_IIIF}/${ARTWORK_IMAGE_ID}/info.json")
    if ! printf '%s' "$_iiif_info" | jq -e . >/dev/null 2>&1; then
      warn "Failed to parse IIIF info.json for image %s" "$ARTWORK_IMAGE_ID"
      _do_retry
      continue
    fi
    _width=$(printf '%s' "$_iiif_info" | jq -r '.width')
    _height=$(printf '%s' "$_iiif_info" | jq -r '.height')
    if [ "$AIC_ORIENTATION" = "landscape" ] && [ "$_width" -ge "$_height" ]; then
      trace "Found landscape image: %s (%sx%s)" "$ARTWORK_TITLE" "$_width" "$_height"
      AIC_SIZE="${AIC_RESOLUTION_W},"
      break
    elif [ "$AIC_ORIENTATION" = "portrait" ] && [ "$_height" -ge "$_width" ]; then
      trace "Found portrait image: %s (%sx%s)" "$ARTWORK_TITLE" "$_width" "$_height"
      AIC_SIZE=",${AIC_RESOLUTION_H}"
      break
    elif [ "$AIC_ORIENTATION" = "square" ] && [ "$_width" -eq "$_height" ]; then
      trace "Found square image: %s (%sx%s)" "$ARTWORK_TITLE" "$_width" "$_height"
      AIC_SIZE="${AIC_RESOLUTION_W},"
      break
    else
      info "Skipping %s: not %s (%sx%s)" "$ARTWORK_TITLE" "$AIC_ORIENTATION" "$_width" "$_height"
      _do_retry
      continue
    fi
  done
else
  aic_query

  # Compute the size
  _iiif_info=$(run_curl \
                  --header "AIC-User-Agent: $AIC_USER_AGENT" \
                  "${AIC_IIIF}/${ARTWORK_IMAGE_ID}/info.json")
  printf '%s' "$_iiif_info" | jq -e . >/dev/null || error "Failed to parse IIIF info.json for image %s" "$ARTWORK_IMAGE_ID"
  _width=$(printf '%s' "$_iiif_info" | jq -r '.width')
  _height=$(printf '%s' "$_iiif_info" | jq -r '.height')
  if [ "$_width" -ge "$_height" ]; then
    trace "Found landscape image: %s (%sx%s)" "$ARTWORK_TITLE" "$_width" "$_height"
    AIC_SIZE="${AIC_RESOLUTION_W},"
    AIC_SIZE="${AIC_MAX_SIZE},"
  elif [ "$_height" -ge "$_width" ]; then
    trace "Found portrait image: %s (%sx%s)" "$ARTWORK_TITLE" "$_width" "$_height"
    AIC_SIZE=",${AIC_RESOLUTION_H}"
    AIC_SIZE=",${AIC_MAX_SIZE}"
  elif [ "$_width" -eq "$_height" ]; then
    trace "Found square image: %s (%sx%s)" "$ARTWORK_TITLE" "$_width" "$_height"
    AIC_SIZE="${AIC_RESOLUTION_W},"
    AIC_SIZE="${AIC_MAX_SIZE},"
  fi
fi


ARTWORK_URL="${AIC_IIIF}/${ARTWORK_IMAGE_ID}/full/${AIC_SIZE}/0/default.jpg"
OUTPUT="${1:-"-"}"

# Download to a temp file when output is stdout, otherwise download to the requested file
if [ "$OUTPUT" = "-" ]; then
  IMG_TMP="$(mktemp -u).jpg"
  IMG_PATH="$IMG_TMP"
else
  IMG_PATH="$OUTPUT"
fi
run_curl \
  --header "AIC-User-Agent: $AIC_USER_AGENT" \
  --output "$IMG_PATH" \
  "$ARTWORK_URL"
info "Downloaded artwork: %s (%s) by %s (path: %s)" "$ARTWORK_TITLE" "$ARTWORK_DATE" "$ARTWORK_ARTIST" "$IMG_PATH"

# Center the image on a colored canvas at the exact target resolution
if [ -n "$AIC_BACKGROUND" ] && [ -n "$AIC_RESOLUTION" ]; then
  trace "Centering image on %s %s canvas" "$AIC_RESOLUTION" "$AIC_BACKGROUND"
  if magick_convert \
        -size "${AIC_RESOLUTION_W}x${AIC_RESOLUTION_H}" "xc:${AIC_BACKGROUND}" \
        "$IMG_PATH" \
        -gravity center \
        -composite; then
    info "Centered image on %sx%s %s canvas" "$AIC_RESOLUTION_W" "$AIC_RESOLUTION_H" "$AIC_BACKGROUND"
  else
    warn "ImageMagick not found or centering failed; leaving original image"
  fi
fi

# Annotate image with title, date and artist using ImageMagick if available
if [ "$AIC_ANNOTATE" = "0" ]; then
  info "Annotation disabled, skipping"
else
  trace "Annotating image with title, date and artist using ImageMagick if available"
  TEXT="$(printf '%s (%s) - %s' "$ARTWORK_TITLE" "$ARTWORK_DATE" "$ARTWORK_ARTIST")"
  # Draw white text with a thin black stroke for readability in the lower-left corner
  if magick_convert "$IMG_PATH" \
        -gravity SouthWest \
        -fill white \
        -stroke '#000000' \
        -strokewidth 2 \
        -pointsize 24 \
        -annotate +10+10 "$TEXT"; then
    info "Annotated image at %s with title, date and artist" "$IMG_PATH"
  else
    warn "ImageMagick not found or annotation failed; leaving original image"
  fi
fi

# If the output was requested to stdout, stream the (possibly annotated) image
if [ "$OUTPUT" = "-" ]; then
  cat "$IMG_PATH"
  rm -f "$IMG_PATH"
fi
