<?php

use App\Models\User;
use Livewire\Livewire;
use App\Models\FlutterDevice;
use Filament\Facades\Filament;
use App\Models\PushAnnouncement;
use App\Jobs\SendPushAnnouncement;
use Spatie\Permission\Models\Role;
use Illuminate\Http\Client\Request;
use Illuminate\Support\Facades\Bus;
use App\Services\FirebasePushSender;
use Illuminate\Support\Facades\Http;
use Illuminate\Support\Facades\Queue;
use App\Models\PushAnnouncementDelivery;
use App\Filament\Pages\PushAnnouncements;
use App\Jobs\SendPushAnnouncementDelivery;
use Illuminate\Http\Client\ConnectionException;
use Illuminate\Foundation\Testing\RefreshDatabase;

uses(RefreshDatabase::class);

beforeEach(function (): void {
    Filament::setCurrentPanel(Filament::getPanel('admin'));
    $this->superAdmin = User::factory()->create();
    $this->superAdmin->assignRole(Role::findOrCreate('super_admin', 'web'));

    $this->createPushDevice = function (?User $user = null): FlutterDevice {
        $user ??= User::factory()->create();
        $token     = $user->createToken('flutter:test', ['flutter:access'], now()->addDay());
        $pushToken = fake()->uuid();

        $device = FlutterDevice::factory()->create([
            'user_id'                  => $user->id,
            'personal_access_token_id' => $token->accessToken->id,
        ]);
        $device->forceFill(['push_token' => $pushToken, 'push_token_hash' => hash('sha256', $pushToken)])->save();

        return $device;
    };
});

it('restricts the push page to super admins', function (): void {
    $this->get(PushAnnouncements::getUrl())->assertRedirect();

    $ordinaryAdmin = User::factory()->create();
    $ordinaryAdmin->assignRole(Role::findOrCreate('admin', 'web'));
    $this->actingAs($ordinaryAdmin)->get(PushAnnouncements::getUrl())->assertForbidden();

    $this->actingAs($this->superAdmin)->get(PushAnnouncements::getUrl())
        ->assertSuccessful()
        ->assertSee('Push xabar yuborish')
        ->assertSee('Bildirishnoma ko‘rinishi');
});

it('blocks sends when the server credentials are missing', function (): void {
    Queue::fake();
    config(['services.firebase_push' => []]);
    $this->actingAs($this->superAdmin);

    Livewire::test(PushAnnouncements::class)
        ->assertSee('Serverda Firebase loyiha ID’si va yuborish kaliti sozlanishi kerak.')
        ->assertActionDisabled('send');

    $this->assertDatabaseCount('push_announcements', 0);
    Queue::assertNothingPushed();
});

it('queues a validated announcement only after the super admin confirms', function (): void {
    Queue::fake();
    $this->mock(FirebasePushSender::class)->shouldReceive('isConfigured')->andReturnTrue();
    $this->actingAs($this->superAdmin);

    $page = Livewire::test(PushAnnouncements::class)
        ->fillForm(['title' => '  Yangi versiya  ', 'body' => 'Ilovani yangilang.'])
        ->mountAction('send')
        ->assertActionMounted('send');

    expect($page->instance()->getMountedAction()->getModalDescription())
        ->toContain('barcha do‘konlardagi push tokeni ro‘yxatdan o‘tgan faol Android qurilmalarga');

    Queue::assertNothingPushed();
    $page->callMountedAction()->assertHasNoFormErrors()->assertSee('Navbatda');

    $announcement = PushAnnouncement::query()->sole();
    expect($announcement->title)->toBe('Yangi versiya')
        ->and($announcement->body)->toBe('Ilovani yangilang.')
        ->and($announcement->sent_by)->toBe($this->superAdmin->id)
        ->and($announcement->sender_name)->toBe($this->superAdmin->name)
        ->and($announcement->status)->toBe(PushAnnouncement::QUEUED)
        ->and($announcement->recipients_tracked)->toBeTrue();

    Queue::assertPushed(SendPushAnnouncement::class, 1);
    Queue::assertPushed(SendPushAnnouncement::class, fn (SendPushAnnouncement $job): bool => $job->announcementId === $announcement->id && $job->connection === 'database');
});

it('stores the real queue job alongside its announcement', function (): void {
    $this->mock(FirebasePushSender::class)->shouldReceive('isConfigured')->andReturnTrue();
    $this->actingAs($this->superAdmin);

    Livewire::test(PushAnnouncements::class)
        ->fillForm(['title' => 'E’lon', 'body' => 'Xabar yuborish sinovi.'])
        ->callAction('send');

    $this->assertDatabaseHas('push_announcements', ['title' => 'E’lon', 'status' => PushAnnouncement::QUEUED]);
    $this->assertDatabaseCount('jobs', 1);
});

it('validates the title and message before queuing a broadcast', function (): void {
    Queue::fake();
    $this->mock(FirebasePushSender::class)->shouldReceive('isConfigured')->andReturnTrue();
    $this->actingAs($this->superAdmin);

    Livewire::test(PushAnnouncements::class)
        ->fillForm(['title' => '  ', 'body' => str_repeat('x', 301)])
        ->callAction('send')
        ->assertHasFormErrors(['title', 'body' => 'max'], 'form');

    Queue::assertNothingPushed();
    $this->assertDatabaseCount('push_announcements', 0);
});

it('blocks an already opened action when the super admin role is revoked', function (): void {
    Queue::fake();
    $this->mock(FirebasePushSender::class)->shouldReceive('isConfigured')->andReturnTrue();
    $this->actingAs($this->superAdmin);

    $page = Livewire::test(PushAnnouncements::class)
        ->fillForm(['title' => 'E’lon', 'body' => 'Sinov'])
        ->mountAction('send');

    $this->superAdmin->removeRole('super_admin');

    $page->callMountedAction()->assertForbidden();
    Queue::assertNothingPushed();
    $this->assertDatabaseCount('push_announcements', 0);
});

it('does not queue the same request twice', function (): void {
    Queue::fake();
    $this->mock(FirebasePushSender::class)->shouldReceive('isConfigured')->andReturnTrue();
    $this->actingAs($this->superAdmin);
    $page = Livewire::test(PushAnnouncements::class);
    PushAnnouncement::factory()->create(['request_id' => $page->get('requestId')]);

    $page->fillForm(['title' => 'E’lon', 'body' => 'Sinov'])->callAction('send');

    $this->assertDatabaseCount('push_announcements', 1);
    Queue::assertNothingPushed();
});

it('records the Firebase acknowledgement and skips replays of the same job', function (): void {
    $announcement = PushAnnouncement::factory()->create();
    $messageId    = 'projects/oson-pos/messages/ann-1';
    $sender       = $this->mock(FirebasePushSender::class);
    $sender->shouldReceive('send')->once()->with($announcement->title, $announcement->body)->andReturn($messageId);

    $job = new SendPushAnnouncement($announcement->id);
    $job->handle($sender);
    $job->handle($sender);

    $announcement->refresh();
    expect($announcement->status)->toBe(PushAnnouncement::ACCEPTED)
        ->and($announcement->firebase_message_id)->toBe($messageId)
        ->and($announcement->finished_at)->not->toBeNull();
});

it('records failure or an uncertain outcome without resending', function (Throwable $error, string $status): void {
    $announcement = PushAnnouncement::factory()->create();
    $sender       = $this->mock(FirebasePushSender::class);
    $sender->shouldReceive('send')->once()->andThrow($error);

    $job = new SendPushAnnouncement($announcement->id);
    $job->handle($sender);
    $job->handle($sender);

    expect($announcement->refresh()->status)->toBe($status)
        ->and($announcement->firebase_message_id)->toBeNull();
})->with([
    'rejected'  => [new RuntimeException('Invalid credentials'), PushAnnouncement::FAILED],
    'timed out' => [new ConnectionException('Timed out'), PushAnnouncement::UNKNOWN],
]);

it('uses FCM HTTP v1 to send a notification to the common Android topic', function (): void {
    config([
        'services.firebase_push.project_id'  => 'oson-pos-test',
        'services.firebase_push.credentials' => __FILE__,
    ]);
    $sender = Mockery::mock(FirebasePushSender::class)->makePartial()->shouldAllowMockingProtectedMethods();
    $sender->shouldReceive('accessToken')->andReturn('fake-access-token');
    $url       = 'https://fcm.googleapis.com/v1/projects/oson-pos-test/messages:send';
    $messageId = 'projects/oson-pos-test/messages/ann-1';
    Http::preventStrayRequests();
    Http::fake([$url => Http::response(['name' => $messageId])]);

    expect($sender->send('Oson POS', 'Ilovani yangilang.'))->toBe($messageId);

    Http::assertSent(fn (Request $request): bool => $request->method() === 'POST' && $request->url() === $url
        && $request->hasHeader('Authorization', 'Bearer fake-access-token')
        && $request['message']['topic'] === 'oson_pos_announcements'
        && $request['message']['notification'] === ['title' => 'Oson POS', 'body' => 'Ilovani yangilang.']
        && $request['message']['android']['notification']['channel_id'] === 'oson_pos_announcements');
});

it('queues tracked deliveries for active Android push devices only and does not broadcast twice', function (): void {
    Queue::fake();
    $device   = ($this->createPushDevice)();
    $excluded = [];
    foreach (range(1, 5) as $index) {
        $excluded[] = ($this->createPushDevice)();
    }
    $excluded[0]->forceFill(['revoked_at' => now()])->save();
    $excluded[1]->token->forceFill(['expires_at' => now()->subMinute()])->save();
    $excluded[2]->forceFill(['push_token' => null, 'push_token_hash' => null])->save();
    $excluded[3]->token->delete();
    $excluded[4]->forceFill(['platform' => 'ios'])->save();
    $announcement = PushAnnouncement::factory()->create(['recipients_tracked' => true]);
    $sender       = $this->mock(FirebasePushSender::class);
    $sender->shouldNotReceive('send');
    $sender->shouldNotReceive('sendToToken');

    $job = new SendPushAnnouncement($announcement->id);
    $job->handle($sender);
    $job->handle($sender);

    $delivery = $announcement->deliveries()->sole();
    expect($delivery->device_id)->toBe($device->id)
        ->and($delivery->user_id)->toBe($device->user_id)
        ->and($delivery->push_token_hash)->toBe($device->push_token_hash)
        ->and($announcement->fresh()->status)->toBe(PushAnnouncement::SENDING);
    Queue::assertPushed(SendPushAnnouncementDelivery::class, 1);
    Queue::assertPushed(SendPushAnnouncementDelivery::class, fn ($job): bool => $job->connection === 'database' && $job->deliveryId === $delivery->id);
});

it('counts each accepted user once across devices and shows partial progress in the admin page', function (): void {
    Queue::fake();
    $first        = ($this->createPushDevice)();
    $second       = ($this->createPushDevice)($first->user);
    $third        = ($this->createPushDevice)();
    $announcement = PushAnnouncement::factory()->create(['recipients_tracked' => true]);
    $sender       = $this->mock(FirebasePushSender::class);
    (new SendPushAnnouncement($announcement->id))->handle($sender);
    $sender->shouldReceive('sendToToken')->once()->with($first->push_token, $announcement->title, $announcement->body, [
        'type' => 'push_announcement', 'announcement_id' => (string) $announcement->id,
    ])->andReturn('first-message');
    $sender->shouldReceive('sendToToken')->once()->with($second->push_token, $announcement->title, $announcement->body, Mockery::type('array'))->andReturn('second-message');
    $sender->shouldReceive('sendToToken')->once()->with($third->push_token, $announcement->title, $announcement->body, Mockery::type('array'))->andThrow(new RuntimeException('Rejected'));
    $sender->shouldReceive('isConfigured')->andReturnTrue();

    $deliveries = $announcement->deliveries()->orderBy('id')->get();
    $firstJob   = new SendPushAnnouncementDelivery($deliveries[0]->id);
    $firstJob->handle($sender);
    $firstJob->handle($sender);
    $firstJob->failed(new RuntimeException('Late worker failure'));

    $counts = PushAnnouncement::query()->withRecipientCounts()->findOrFail($announcement->id);
    expect($counts->accepted_users_count)->toBe(1)
        ->and($counts->recipient_users_count)->toBe(2)
        ->and($counts->status)->toBe(PushAnnouncement::SENDING);

    $this->actingAs($this->superAdmin);
    $page = Livewire::test(PushAnnouncements::class)->assertSee('Firebase qabul qilgan')->assertSee('1 / 2 foydalanuvchi');

    (new SendPushAnnouncementDelivery($deliveries[1]->id))->handle($sender);
    (new SendPushAnnouncementDelivery($deliveries[2]->id))->handle($sender);
    $page->call('$refresh')->assertSee('Qisman yuborildi')->assertSee('1 / 2 foydalanuvchi');
    expect($announcement->fresh()->status)->toBe(PushAnnouncement::PARTIAL)
        ->and($announcement->fresh()->finished_at)->not->toBeNull()
        ->and($deliveries[0]->fresh()->firebase_message_id)->toBe('first-message');

    $first->user->delete();
    expect(PushAnnouncement::query()->withRecipientCounts()->findOrFail($announcement->id)->accepted_users_count)->toBe(1);
});

it('records tracked delivery outcomes without retrying a rejected or uncertain send', function (?Throwable $error, ?string $messageId, string $status): void {
    Queue::fake();
    ($this->createPushDevice)();
    $announcement = PushAnnouncement::factory()->create(['recipients_tracked' => true]);
    $sender       = $this->mock(FirebasePushSender::class);
    (new SendPushAnnouncement($announcement->id))->handle($sender);
    $expectation = $sender->shouldReceive('sendToToken')->once();
    if ($error) {
        $expectation->andThrow($error);
    } else {
        $expectation->andReturn($messageId);
    }
    $delivery = $announcement->deliveries()->sole();
    $job      = new SendPushAnnouncementDelivery($delivery->id);
    $job->handle($sender);
    $job->handle($sender);

    $counts = PushAnnouncement::query()->withRecipientCounts()->findOrFail($announcement->id);
    expect($delivery->fresh()->status)->toBe($status)
        ->and($counts->status)->toBe($status)
        ->and($counts->accepted_users_count)->toBe($status === PushAnnouncement::ACCEPTED ? 1 : 0)
        ->and($counts->recipient_users_count)->toBe(1);
})->with([
    'accepted'           => [null, 'accepted-message', PushAnnouncement::ACCEPTED],
    'rejected'           => [new RuntimeException('Rejected'), null, PushAnnouncement::FAILED],
    'timeout'            => [new ConnectionException('Timed out'), null, PushAnnouncement::UNKNOWN],
    'no acknowledgement' => [null, null, PushAnnouncement::UNKNOWN],
]);

it('skips devices whose session or push token changed while the announcement was queued', function (string $change): void {
    Queue::fake();
    $device       = ($this->createPushDevice)();
    $announcement = PushAnnouncement::factory()->create(['recipients_tracked' => true]);
    $sender       = $this->mock(FirebasePushSender::class);
    $sender->shouldNotReceive('sendToToken');
    (new SendPushAnnouncement($announcement->id))->handle($sender);
    match ($change) {
        'revoked' => $device->forceFill(['revoked_at' => now()])->save(),
        'expired' => $device->token->forceFill(['expires_at' => now()->subMinute()])->save(),
        'rotated' => $device->forceFill(['push_token_hash' => hash('sha256', 'new-token')])->save(),
        'deleted' => $device->delete(),
    };

    $delivery = $announcement->deliveries()->sole();
    (new SendPushAnnouncementDelivery($delivery->id))->handle($sender);

    expect($delivery->fresh()->status)->toBe(PushAnnouncementDelivery::SKIPPED)
        ->and($announcement->fresh()->status)->toBe(PushAnnouncement::NO_RECIPIENTS)
        ->and(PushAnnouncement::query()->withRecipientCounts()->findOrFail($announcement->id)->accepted_users_count)->toBe(0);
})->with(['revoked', 'expired', 'rotated', 'deleted']);

it('shows no recipients honestly and keeps historical topic counts unknown', function (): void {
    Queue::fake();
    PushAnnouncement::factory()->create(['status' => PushAnnouncement::ACCEPTED, 'title' => 'Old topic broadcast']);
    $announcement = PushAnnouncement::factory()->create(['recipients_tracked' => true]);
    $sender       = $this->mock(FirebasePushSender::class);
    $sender->shouldReceive('isConfigured')->andReturnTrue();
    (new SendPushAnnouncement($announcement->id))->handle($sender);

    expect($announcement->fresh()->status)->toBe(PushAnnouncement::NO_RECIPIENTS);
    Queue::assertNothingPushed();
    $this->actingAs($this->superAdmin);
    Livewire::test(PushAnnouncements::class)
        ->assertSee('Old topic broadcast')
        ->assertSee('Noma’lum')
        ->assertSee('Qabul qiluvchi yo‘q')
        ->assertSee('0 / 0 foydalanuvchi');
});

it('records a worker failure without counting it as an accepted user', function (): void {
    $delivery = PushAnnouncementDelivery::factory()->create(['status' => PushAnnouncement::SENDING]);
    $job      = new SendPushAnnouncementDelivery($delivery->id);
    $job->failed(new RuntimeException('Worker timed out'));

    expect($delivery->fresh()->status)->toBe(PushAnnouncement::UNKNOWN)
        ->and($delivery->announcement->status)->toBe(PushAnnouncement::UNKNOWN);
});

it('uses the announcement notification channel when sending a tracked token message', function (): void {
    config(['services.firebase_push.project_id' => 'oson-pos-test', 'services.firebase_push.credentials' => __FILE__]);
    $sender = Mockery::mock(FirebasePushSender::class)->makePartial()->shouldAllowMockingProtectedMethods();
    $sender->shouldReceive('accessToken')->andReturn('fake-access-token');
    Http::preventStrayRequests();
    Http::fake(['fcm.googleapis.com/*' => Http::response(['name' => 'tracked-message'])]);

    expect($sender->sendToToken('device-token', 'E’lon', 'Xabar', ['type' => 'push_announcement', 'announcement_id' => '42']))->toBe('tracked-message');

    Http::assertSent(fn (Request $request): bool => $request['message']['token'] === 'device-token'
        && !isset($request['message']['topic'])
        && $request['message']['android']['notification']['channel_id'] === FirebasePushSender::TOPIC
        && $request['message']['data']['announcement_id'] === '42');
});

it('persists tracked recipients and their database jobs together', function (): void {
    $device       = ($this->createPushDevice)();
    $announcement = PushAnnouncement::factory()->create(['recipients_tracked' => true]);
    (new SendPushAnnouncement($announcement->id))->handle($this->mock(FirebasePushSender::class));

    $this->assertDatabaseCount('jobs', 1);
    $this->assertDatabaseHas('push_announcement_deliveries', [
        'push_announcement_id' => $announcement->id, 'device_id' => $device->id, 'status' => PushAnnouncement::QUEUED,
    ]);
});

it('rolls back prepared recipients when their jobs cannot be queued', function (): void {
    ($this->createPushDevice)();
    $announcement = PushAnnouncement::factory()->create(['recipients_tracked' => true]);
    Bus::shouldReceive('dispatch')->once()->andThrow(new RuntimeException('Queue unavailable'));
    $sender = $this->mock(FirebasePushSender::class);
    $job    = new SendPushAnnouncement($announcement->id);

    expect(fn () => $job->handle($sender))->toThrow(RuntimeException::class, 'Queue unavailable');
    $job->failed(new RuntimeException('Queue unavailable'));

    $this->assertDatabaseCount('push_announcement_deliveries', 0);
    $this->assertDatabaseCount('jobs', 0);
    expect($announcement->fresh()->status)->toBe(PushAnnouncement::UNKNOWN);
});
