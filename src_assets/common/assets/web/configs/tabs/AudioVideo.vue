<script setup>
import {ref} from 'vue'
import {$tp} from '../../platform-i18n'
import PlatformLayout from '../../PlatformLayout.vue'
import AdapterNameSelector from './audiovideo/AdapterNameSelector.vue'
import DisplayOutputSelector from './audiovideo/DisplayOutputSelector.vue'
import DisplayDeviceOptions from "./audiovideo/DisplayDeviceOptions.vue";
import DisplayModesSettings from "./audiovideo/DisplayModesSettings.vue";
import Checkbox from "../../Checkbox.vue";

const props = defineProps([
  'platform',
  'config',
])

const config = ref(props.config)
</script>

<template>
  <div id="audio-video" class="config-page">
    <!-- Audio Sink -->
    <div class="mb-3">
      <label for="audio_sink" class="form-label">{{ $t('config.audio_sink') }}</label>
      <input type="text" class="form-control" id="audio_sink"
             :placeholder="$tp('config.audio_sink_placeholder', 'alsa_output.pci-0000_09_00.3.analog-stereo')"
             v-model="config.audio_sink" />
      <div class="form-text">
        {{ $tp('config.audio_sink_desc') }}<br>
        <PlatformLayout :platform="platform">
          <template #windows>
            <pre>tools\audio-info.exe</pre>
          </template>
          <template #freebsd>
            <pre>pacmd list-sinks | grep "name:"</pre>
            <pre>pactl info | grep Source</pre>
          </template>
          <template #linux>
            <pre>pacmd list-sinks | grep "name:"</pre>
            <pre>pactl info | grep Source</pre>
          </template>
          <template #macos>
            <a href="https://github.com/mattingalls/Soundflower" target="_blank">Soundflower</a><br>
            <a href="https://github.com/ExistentialAudio/BlackHole" target="_blank">BlackHole</a>.
          </template>
        </PlatformLayout>
      </div>
    </div>


    <PlatformLayout :platform="platform">
      <template #windows>
        <!-- Virtual Sink -->
        <div class="mb-3">
          <label for="virtual_sink" class="form-label">{{ $t('config.virtual_sink') }}</label>
          <input type="text" class="form-control" id="virtual_sink" :placeholder="$t('config.virtual_sink_placeholder')"
                 v-model="config.virtual_sink" />
          <div class="form-text">{{ $t('config.virtual_sink_desc') }}</div>
        </div>

        <!-- Install Steam Audio Drivers -->
        <Checkbox class="mb-3"
                  id="install_steam_audio_drivers"
                  locale-prefix="config"
                  v-model="config.install_steam_audio_drivers"
                  default="true"
        ></Checkbox>
      </template>
    </PlatformLayout>

    <!-- Disable Audio -->
    <Checkbox class="mb-3"
              id="stream_audio"
              locale-prefix="config"
              v-model="config.stream_audio"
              default="true"
    ></Checkbox>

    <AdapterNameSelector
        :platform="platform"
        :config="config"
    />

    <DisplayOutputSelector
      :platform="platform"
      :config="config"
    />

    <Checkbox v-if="platform === 'macos'"
              class="mb-3"
              id="virtual_display"
              locale-prefix="config"
              v-model="config.virtual_display"
              default="true"
    ></Checkbox>
    <div v-if="platform === 'macos' && config.virtual_display !== 'disabled'" class="mb-3 ms-4">
      <div class="mb-3">
        <label for="virtual_display_resolution" class="form-label">{{ $t('config.virtual_display_resolution') }}</label>
        <input type="text" class="form-control" id="virtual_display_resolution" placeholder="2560x1440"
               v-model="config.virtual_display_resolution" />
        <div class="form-text">{{ $t('config.virtual_display_resolution_desc') }}</div>
      </div>
      <div class="mb-3">
        <label for="virtual_display_fps" class="form-label">{{ $t('config.virtual_display_fps') }}</label>
        <input type="number" class="form-control" id="virtual_display_fps" placeholder="0" min="0" max="1000"
               v-model="config.virtual_display_fps" />
        <div class="form-text">{{ $t('config.virtual_display_fps_desc') }}</div>
      </div>
      <Checkbox id="virtual_display_hidpi"
                locale-prefix="config"
                v-model="config.virtual_display_hidpi"
                default="true"
      ></Checkbox>
      <Checkbox id="virtual_display_persist"
                locale-prefix="config"
                v-model="config.virtual_display_persist"
                default="false"
      ></Checkbox>
    </div>
    <Checkbox v-if="platform === 'macos'"
              class="mb-3"
              id="drop_stale_frames_macos"
              locale-prefix="config"
              v-model="config.drop_stale_frames_macos"
              default="true"
    ></Checkbox>
    <Checkbox v-if="platform === 'macos'"
              class="mb-3"
              id="adaptive_bitrate"
              locale-prefix="config"
              v-model="config.adaptive_bitrate"
              default="false"
    ></Checkbox>
    <Checkbox v-if="platform === 'macos'"
              class="mb-3"
              id="show_cursor"
              locale-prefix="config"
              v-model="config.show_cursor"
              default="true"
    ></Checkbox>

    <DisplayDeviceOptions
      :platform="platform"
      :config="config"
    />

    <!-- Display Modes -->
    <DisplayModesSettings
        :platform="platform"
        :config="config"
    />

  </div>
</template>

<style scoped>
</style>
