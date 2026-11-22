<?php

namespace App\Models;

use Illuminate\Database\Eloquent\Model;
use Illuminate\Database\Eloquent\Builder;
use Database\Factories\PushAnnouncementFactory;
use Illuminate\Database\Eloquent\Relations\HasMany;
use Illuminate\Database\Eloquent\Factories\HasFactory;

class PushAnnouncement extends Model
{
    /** @use HasFactory<PushAnnouncementFactory> */
    use HasFactory;

    public const QUEUED = 'queued';

    public const SENDING = 'sending';

    public const ACCEPTED = 'accepted';

    public const FAILED = 'failed';

    public const UNKNOWN = 'unknown';

    public const PARTIAL = 'partial';

    public const NO_RECIPIENTS = 'no_recipients';

    protected $fillable = ['request_id', 'sent_by', 'sender_name', 'title', 'body', 'recipients_tracked'];

    protected function casts(): array
    {
        return ['recipients_tracked' => 'boolean', 'finished_at' => 'immutable_datetime'];
    }

    public function deliveries(): HasMany
    {
        return $this->hasMany(PushAnnouncementDelivery::class);
    }

    public function scopeWithRecipientCounts(Builder $query): void
    {
        $recipients = PushAnnouncementDelivery::query()
            ->selectRaw('count(distinct user_id)')
            ->whereColumn('push_announcement_id', 'push_announcements.id');

        $query->addSelect([
            'recipient_users_count' => clone $recipients,
            'accepted_users_count'  => $recipients->where('status', self::ACCEPTED),
        ]);
    }

    public function finishRecipientSending(): void
    {
        if ($this->deliveries()->whereIn('status', [self::QUEUED, self::SENDING])->exists()) {
            return;
        }

        $statuses = $this->deliveries()->select('status')->distinct()->pluck('status');

        $status = match (true) {
            $statuses->isEmpty()                                                      => self::NO_RECIPIENTS,
            $statuses->every(fn (string $status): bool => $status === self::ACCEPTED) => self::ACCEPTED,
            $statuses->contains(self::ACCEPTED)                                       => self::PARTIAL,
            $statuses->contains(self::UNKNOWN)                                        => self::UNKNOWN,
            $statuses->contains(self::FAILED)                                         => self::FAILED,
            default                                                                   => self::NO_RECIPIENTS,
        };

        $this->forceFill(['status' => $status, 'finished_at' => now()])->save();
    }

    public function statusLabel(): string
    {
        return match ($this->status) {
            self::QUEUED        => 'Navbatda',
            self::SENDING       => 'Yuborilmoqda',
            self::ACCEPTED      => 'Firebase qabul qildi',
            self::FAILED        => 'Xatolik',
            self::UNKNOWN       => 'Natija noma’lum',
            self::PARTIAL       => 'Qisman yuborildi',
            self::NO_RECIPIENTS => 'Qabul qiluvchi yo‘q',
        };
    }
}
