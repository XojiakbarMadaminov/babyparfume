<?php

use Illuminate\Support\Facades\Schema;
use Illuminate\Database\Schema\Blueprint;
use Illuminate\Database\Migrations\Migration;

return new class extends Migration
{
    public function up(): void
    {
        Schema::table('push_announcements', function (Blueprint $table): void {
            $table->boolean('recipients_tracked')->default(false);
        });

        Schema::create('push_announcement_deliveries', function (Blueprint $table): void {
            $table->id();
            $table->foreignId('push_announcement_id')->constrained()->cascadeOnDelete();
            $table->unsignedBigInteger('user_id');
            $table->foreignId('device_id')->nullable()->constrained('flutter_devices')->nullOnDelete();
            $table->char('push_token_hash', 64);
            $table->string('status', 16)->default('queued');
            $table->string('firebase_message_id')->nullable();
            $table->timestamp('finished_at')->nullable();
            $table->timestamps();
            $table->unique(['push_announcement_id', 'device_id']);
            $table->index(['push_announcement_id', 'status', 'user_id'], 'push_announcement_delivery_counts');
        });
    }

    public function down(): void
    {
        Schema::dropIfExists('push_announcement_deliveries');

        Schema::table('push_announcements', function (Blueprint $table): void {
            $table->dropColumn('recipients_tracked');
        });
    }
};
