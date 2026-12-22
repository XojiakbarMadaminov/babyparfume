<?php

namespace App\Services\Printing;

use App\Models\PrintAgent;
use Illuminate\Support\Facades\Cache;

class LocalPrintAccess
{
    public function advertise(PrintAgent $agent, ?array $lan): void
    {
        $key = 'printing.lan.' . $agent->id;
        if (!$lan) {
            Cache::forget($key);

            return;
        }

        Cache::put($key, $lan, now()->addHours(10));
    }

    public function options(PrintAgent $agent, int $userId, int $deviceId): ?array
    {
        $endpoint = Cache::get('printing.lan.' . $agent->id);
        if (!$endpoint || $agent->revoked_at || !$agent->active_store_id) {
            return null;
        }

        $until   = now()->addHours(10)->timestamp;
        $payload = base64_encode(json_encode([
            'agent_id'      => $agent->id,
            'store_id'      => (string) $agent->store_id,
            'user_id'       => $userId,
            'device_id'     => $deviceId,
            'document_type' => 'barcode',
            'fingerprint'   => $endpoint['fingerprint'],
            'expires'       => $until,
        ], JSON_THROW_ON_ERROR));
        $key = hash_hmac('sha256', 'osonpos-labels-v1:' . $agent->id, $agent->token_hash, true);

        return [...$endpoint, 'agent_id' => $agent->id, 'expires' => $until,
            'ticket' => $payload . '.' . base64_encode(hash_hmac('sha256', $payload, $key, true))];
    }
}
