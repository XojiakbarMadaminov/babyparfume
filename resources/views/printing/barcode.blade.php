@php
    $width = ($profile['width_mm'] - 2 * ($profile['layout']['margin_mm'] ?? 1)) * 72 / 25.4;
    $nameSize = $profile['width_mm'] < 40 ? 6 : 9;
    $priceSize = $profile['height_mm'] < 25 ? 7 : 11;
@endphp
<!doctype html><html lang="uz"><head><meta charset="utf-8"><style>
@font-face { font-family: OsonPrint; src: url("file://{{ str_replace('\\', '/', public_path('fonts/DejaVuSans.ttf')) }}") format("truetype"); }
@font-face { font-family: OsonPrint; font-weight: bold; src: url("file://{{ str_replace('\\', '/', base_path('vendor/dompdf/dompdf/lib/fonts/DejaVuSans-Bold.ttf')) }}") format("truetype"); }
@page { margin: 0; } body { margin: 0; font-family: OsonPrint, sans-serif; color: #000; font-size: 0; line-height: 1; }
.label { box-sizing: border-box; padding: {{ (float) ($profile['layout']['margin_mm'] ?? 1) }}mm; text-align: center; page-break-after: always; page-break-inside: avoid; }
.label:last-child { page-break-after: auto; }
.label div { white-space: nowrap; overflow: hidden; }
.name { font-size: {{ $nameSize }}pt; line-height: 1.1; }
.shop { font-weight: bold; font-size: 7pt; line-height: 1; }
.price { font-weight: bold; line-height: 1.1; }
img { display: block; width: 96%; height: {{ min(14, max(5, (float) $profile['height_mm'] * .25)) }}mm; margin: .5mm auto; }
</style></head><body>
@foreach ($payload['labels'] as $label)
<div class="label">
@if ($profile['height_mm'] >= 25 && ($profile['layout']['show_price'] ?? false))
<div class="shop">{{ mb_strimwidth($payload['store_name'], 0, max(1, (int) ($width / 4.9)), '…') }}</div>
@endif
<div class="name">{{ mb_strimwidth($label['name'], 0, max(1, (int) ($width / ($nameSize * .6))), '…') }}</div>
@if ($profile['layout']['show_price'] ?? false)
@php($price = number_format((float) $label['price'], 0, '.', ' ') . ' so‘m')
<div class="price" style="font-size: {{ min($priceSize, $width / (mb_strlen($price) * .7)) }}pt">{{ $price }}</div>
@endif
<img src="{{ $label['svg'] }}" alt="Barcode"><div style="font-size: {{ min($profile['width_mm'] < 40 ? 6 : 8, $width / (strlen($label['barcode']) * .65)) }}pt">{{ $label['barcode'] }}</div>
</div>
@endforeach
</body></html>
