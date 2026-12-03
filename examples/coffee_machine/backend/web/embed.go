// Package web embeds the single-page UI served by the backend.
package web

import "embed"

//go:embed index.html app.js style.css hls.min.js
var Assets embed.FS
