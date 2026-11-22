<?php

namespace App\Jobs;

use Throwable;
use App\Models\FlutterDevice;
use App\Models\PushAnnouncement;
use App\Services\FirebasePushSender;
use App\Models\PushAnnouncementDelivery;
use Illuminate\Foundation\Queue\Queueable;
use Illuminate\Contracts\Queue\ShouldQueue;
use Illuminate\Http\Client\ConnectionException;

class SendPushAnnouncementDelivery implements ShouldQueue
{
    use Queueable;

    public int $tries = 1;

    public int $timeout = 30;

    public bool $failOnTimeout = true;

    public function __construct(public int $deliveryId) {}

    public function handle(FirebasePushSender $sender): void
    {
        $claimed = PushAnnouncementDelivery::query()->whereKey($this->deliveryId)
            ->where('status', PushAnnouncement::QUEUED)->update(['status' => PushAnnouncement::SENDING]);

        if ($claimed === 0) {
            return;
        }

        $delivery = PushAnnouncementDelivery::query()->with('announcement')->findOrFail($this->deliveryId);

        try {
            $device = FlutterDevice::query()->announcementRecipients()->whereKey($delivery->device_id)
                ->where('user_id', $delivery->user_id)->where('push_token_hash', $delivery->push_token_hash)->first();

            if (!$device) {
                $this->finish(PushAnnouncementDelivery::SKIPPED);

                return;
            }

            $messageId = $sender->sendToToken($device->push_token, $delivery->announcement->title, $delivery->announcement->body, [
                'type'            => 'push_announcement',
                'announcement_id' => (string) $delivery->push_announcement_id,
            ]);
        } catch (ConnectionException) {
            $this->finish(PushAnnouncement::UNKNOWN);

            return;
        } catch (Throwable) {
            $this->finish(PushAnnouncement::FAILED);

            return;
        }

        $this->finish($messageId === null ? PushAnnouncement::UNKNOWN : PushAnnouncement::ACCEPTED, $messageId);
    }

    public function failed(?Throwable $exception): void
    {
        $this->finish(PushAnnouncement::UNKNOWN);
    }

    private function finish(string $status, ?string $messageId = null): void
    {
        $delivery = PushAnnouncementDelivery::query()->find($this->deliveryId);

        if (!$delivery) {
            return;
        }

        $delivery->getConnection()->transaction(function () use ($delivery, $status, $messageId): void {
            $announcement = $delivery->announcement()->lockForUpdate()->first();

            if (!$announcement) {
                return;
            }

            $updated = PushAnnouncementDelivery::query()->whereKey($delivery->id)
                ->whereIn('status', [PushAnnouncement::QUEUED, PushAnnouncement::SENDING])
                ->update(['status' => $status, 'firebase_message_id' => $messageId, 'finished_at' => now()]);

            if ($updated > 0) {
                $announcement->finishRecipientSending();
            }
        });
    }
}
