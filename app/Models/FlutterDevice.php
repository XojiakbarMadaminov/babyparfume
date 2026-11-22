<?php

namespace App\Models;

use Illuminate\Database\Eloquent\Model;
use Laravel\Sanctum\PersonalAccessToken;
use Illuminate\Database\Eloquent\Builder;
use Illuminate\Database\Eloquent\Relations\BelongsTo;
use Illuminate\Database\Eloquent\Factories\HasFactory;

class FlutterDevice extends Model
{
    /** @use HasFactory<\Database\Factories\FlutterDeviceFactory> */
    use HasFactory;

    protected $fillable = [
        'user_id',
        'device_uuid',
        'name',
        'platform',
        'personal_access_token_id',
        'revoked_at',
    ];

    protected function casts(): array
    {
        return ['revoked_at' => 'immutable_datetime', 'personal_access_token_id' => 'integer', 'push_token' => 'encrypted'];
    }

    protected $hidden = ['push_token', 'push_token_hash'];

    public function scopeAnnouncementRecipients(Builder $query): void
    {
        $query->where('platform', 'android')
            ->whereNull('revoked_at')
            ->whereNotNull('push_token')
            ->whereNotNull('push_token_hash')
            ->whereHas('token', fn (Builder $query) => $query
                ->where(fn (Builder $query) => $query->whereNull('expires_at')->orWhere('expires_at', '>', now())));
    }

    public function user(): BelongsTo
    {
        return $this->belongsTo(User::class);
    }

    public function token(): BelongsTo
    {
        return $this->belongsTo(PersonalAccessToken::class, 'personal_access_token_id');
    }
}
