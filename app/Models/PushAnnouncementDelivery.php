<?php

namespace App\Models;

use Illuminate\Database\Eloquent\Model;
use Illuminate\Database\Eloquent\Relations\BelongsTo;
use Illuminate\Database\Eloquent\Factories\HasFactory;

class PushAnnouncementDelivery extends Model
{
    /** @use HasFactory<\Database\Factories\PushAnnouncementDeliveryFactory> */
    use HasFactory;

    public const SKIPPED = 'skipped';

    protected $guarded = [];

    protected $hidden = ['push_token_hash'];

    protected function casts(): array
    {
        return ['finished_at' => 'immutable_datetime'];
    }

    public function announcement(): BelongsTo
    {
        return $this->belongsTo(PushAnnouncement::class, 'push_announcement_id');
    }

    public function device(): BelongsTo
    {
        return $this->belongsTo(FlutterDevice::class, 'device_id');
    }
}
