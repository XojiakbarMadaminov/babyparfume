<?php

namespace Database\Factories;

use App\Models\FlutterDevice;
use App\Models\PushAnnouncement;
use Illuminate\Database\Eloquent\Factories\Factory;

/**
 * @extends \Illuminate\Database\Eloquent\Factories\Factory<\App\Models\PushAnnouncementDelivery>
 */
class PushAnnouncementDeliveryFactory extends Factory
{
    /**
     * Define the model's default state.
     *
     * @return array<string, mixed>
     */
    public function definition(): array
    {
        return [
            'push_announcement_id' => PushAnnouncement::factory()->state(['recipients_tracked' => true]),
            'device_id'            => FlutterDevice::factory(),
            'user_id'              => fn (array $attributes): int => FlutterDevice::query()->findOrFail($attributes['device_id'])->user_id,
            'push_token_hash'      => hash('sha256', fake()->uuid()),
            'status'               => PushAnnouncement::QUEUED,
        ];
    }
}
