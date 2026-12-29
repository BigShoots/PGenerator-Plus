/*
 * Copyright (c) 2017-2021 Biasiotto Riccardo
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation; either version 3 of the License, or
 * (at your option) any later version.

 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.

 * You should have received a copy of the GNU General Public License
 * along with this program.  If not, see <http://www.gnu.org/licenses/>.
 *
 * See the File README and COPYING for more detail about License
 *
*/

#include "ofApp.h"
#include <algorithm>
#include <cerrno>
#include <climits>
#include <cstdio>
#include <cstdlib>
#include <string>

/* Start Patch RPI P4 */
#include "rgb2ycbcr.h"
/* End Patch RPI P4 */

namespace {

inline float normalize10bitComponent(int value) {
 float normalized = static_cast<float>(value) / 1023.0f;
 if (normalized < 0.0f) return 0.0f;
 if (normalized > 1.0f) return 1.0f;
 return normalized;
}

inline void ofSet10bitColor(int red, int green, int blue, int alpha = 1023) {
 ofSetColor(ofFloatColor(normalize10bitComponent(red), normalize10bitComponent(green), normalize10bitComponent(blue), normalize10bitComponent(alpha)));
}

inline void ofClear10bit(int red, int green, int blue, int alpha = 1023) {
 ofClear(ofFloatColor(normalize10bitComponent(red), normalize10bitComponent(green), normalize10bitComponent(blue), normalize10bitComponent(alpha)));
}

inline bool usesPackedTransportEncoding() {
 return ofxRPI4Window::is_std_DoVi ||
	 (ofxRPI4Window::isDoVi && !ofxRPI4Window::is_std_DoVi &&
	  ofxRPI4Window::avi_info.output_format == 0 &&
	  ofxRPI4Window::avi_info.rgb_quant_range == 2) ||
	 (!ofxRPI4Window::isHDR && !ofxRPI4Window::isDoVi && !ofxRPI4Window::is_std_DoVi &&
	  ofxRPI4Window::avi_info.output_format != 0);
}

inline bool usesDolbyVisionTransport() {
 return ofxRPI4Window::isDoVi || ofxRPI4Window::is_std_DoVi;
}

// Colorimetry for the Y'CbCr encode (shader and CPU paths). HDR10 and
// low-latency DV put BT.2020 in the AVI InfoFrame whatever the conf says.
// The window is the active mode, so its height is the active line count.
inline int encodeColorimetry() {
 return YCbCrEncodeColorimetry(ofxRPI4Window::avi_info.colorimetry,
	 ofxRPI4Window::isHDR && !ofxRPI4Window::is_std_DoVi, ofGetWindowHeight());
}

}

// Pattern-file TEXT/IMAGE fields feed fixed-size buffers and the font/image
// draw paths; a load-time cap keeps over-long values out of every consumer.
// Over-long fields are truncated with a logged notice instead of crashing.
static const size_t MAX_PATTERN_FIELD_LEN = 240;
static std::string checked_field(const std::string& value, const char* field) {
 if(value.size() <= MAX_PATTERN_FIELD_LEN)
  return value;
 // Cut on a UTF-8 boundary: byte 240 belongs to the dropped tail when it is
 // a continuation byte (10xxxxxx), so back off to the next start byte.
 size_t cut = MAX_PATTERN_FIELD_LEN;
 while(cut > 0 && (static_cast<unsigned char>(value[cut]) & 0xC0) == 0x80)
  --cut;
 std::string msg = std::string("Pattern file: ") + field +
  " field truncated from " + std::to_string(value.size()) +
  " to " + std::to_string(cut) + " bytes";
 ofLogWarning("ofApp") << msg;
 return value.substr(0, cut);
}

// Numeric pattern-file fields. boost::lexical_cast threw on a malformed value
// (BG=broken,0,0) and the split results were indexed unchecked, so one bad
// line ended the renderer. These accept a decimal int with optional sign and
// surrounding blanks; on anything else the line is logged and ignored, so the
// previous value stays in effect.
static bool parse_pattern_int(const std::string& text, int& out) {
 const char* s = text.c_str();
 char* end = NULL;
 errno = 0;
 long v = strtol(s, &end, 10);
 if(end == s || errno == ERANGE || v < INT_MIN || v > INT_MAX)
  return false;
 while(*end == ' ' || *end == '\t' || *end == '\r' || *end == '\n')
  ++end;
 if(*end != '\0')
  return false;
 out = static_cast<int>(v);
 return true;
}

static bool parse_pattern_ints(const std::string& text, size_t count, int* out) {
 std::vector<int> v;
 size_t start = 0;
 while(true) {
  size_t comma = text.find(',', start);
  int n;
  if(!parse_pattern_int(text.substr(start, comma == std::string::npos ? std::string::npos : comma - start), n))
   return false;
  v.push_back(n);
  if(comma == std::string::npos)
   break;
  start = comma + 1;
 }
 if(v.size() != count)
  return false;
 for(size_t k = 0; k < count; k++)
  out[k] = v[k];
 return true;
}

static bool pattern_int_field(const std::string& key, const std::string& text, int& out) {
 if(parse_pattern_int(text, out))
  return true;
 ofLogWarning("ofApp") << "Pattern file: " << key << "=" << text << " ignored (not a number)";
 return false;
}

static bool pattern_int_fields(const std::string& key, const std::string& text, size_t count, int* out) {
 if(parse_pattern_ints(text, count, out))
  return true;
 ofLogWarning("ofApp") << "Pattern file: " << key << "=" << text << " ignored (" << count << " numbers expected)";
 return false;
}

/*
 ##########################################################
 #                           Setup                        #
 ##########################################################
*/
void ofApp::setup(){
 ofSetBackgroundAuto(true); 
 /* Start Patch RPI P4 */
 setBackground(def_r,def_g,def_b);
 /* Unity CSC (patched vc4, issue 74): the kernel no longer turns
  * framebuffer 0 into wire 16, so the default idle surround must be
  * Limited black itself. Explicit pattern background codes still pass
  * through untouched (0 stays super-black, as sent). */
 if(ofxRPI4Window::rgbLimitedPassthrough() && def_r==0 && def_g==0 && def_b==0) {
  int depth=ofxRPI4Window::bit_depth;
  if(depth != 10 && depth != 12) depth=8;
  background_color[0]=background_color[1]=background_color[2]=
   float(16 << (depth-8)) / float((1 << depth) - 1);
 }
 /* End Patch RPI P4 */
 ofHideCursor();

 /* Pid Creation */
 std::ofstream pidfile (pid_file);
 pidfile << getpid();
 pidfile.close();
}

/*
 ##########################################################
 #                           Update                       #
 ##########################################################
*/
void ofApp::update(){
 // Consume pattern changes before rendering starts. A notification during
 // draw() must wait for the next update so the current frame stays complete.
 string return_file=tmp_dir+ofToString("/running/return");
 ifstream r(return_file.c_str());
 if (r.good()) {
  r.close();
  open_file=1;
  save_images=0;
  unlink(return_file.c_str());
 }

 std::string str; 

 if(open_file) {
  i=0;
  frame=frame_to_draw=entered=0;
  p_name=m_name="";
  source_max=255;
  source_max_set=0;
  n_draw[frame]=0;
  int dropped_frames=0, dropped_draws=0;
  ofApp::log("\n\n");
  ofApp::log("***********************************");
  ofApp::log("*             Open File           *");
  ofApp::log("***********************************");
  std::ifstream file(path);
  while (std::getline(file, str)) {
   entered=1;
   open_file=0;
   last_frame_time=0;
   std::vector<std::string> el;
   boost::split(el, str, boost::is_any_of("="));
   if(el.size() < 2)
    el.resize(2); // a key without "=": empty value, never read past el
   if(el[0] == "DRAW") {
    draw_type=el[1];
   }
   if(el[0] == "TEXT")
    text_to_write=checked_field(el[1], "TEXT");
   if(el[0] == "PATTERN_NAME")
    p_name=el[1];
   if(el[0] == "MOVIE_NAME")
    m_name=el[1];
   if(el[0] == "IMAGE") {
    img_file=checked_field(el[1], "IMAGE");
   }
   if(el[0] == "ROTATE")
    pattern_int_field(el[0], el[1], img_rotate);
   if(el[0] == "DIM") {
    int v[2];
    if(pattern_int_fields(el[0], el[1], 2, v)) {
     dim1=v[0];
     dim2=v[1];
    }
   }
   if(el[0] == "RESOLUTION")
    pattern_int_field(el[0], el[1], resolution);
   if(el[0] == "RGB") {
    int v[3];
    if(pattern_int_fields(el[0], el[1], 3, v)) {
     red=v[0];
     green=v[1];
     blue=v[2];
    }
   }
   /* Start Patch RPI P4 */
   if(el[0] == "BITS" && pattern_int_field(el[0], el[1], bits)) {
    ofxRPI4Window::bit_depth = bits;
    if (!usesDolbyVisionTransport())
     ofxRPI4Window::avi_info.max_bpc = bits;
 //   ofxRPI4Window::colorspace_on=1;
   }
   if(el[0] == "SOURCE_MAX") {
    if(!pattern_int_field(el[0], el[1], source_max))
     source_max=255;
    if(source_max != 255 && source_max != 1023 && source_max != 4095)
     source_max=255;
    source_max_set=1;
   }
   /* End Patch RPI P4 */
   if(el[0] == "POSITION") {
    int v[2];
    if(pattern_int_fields(el[0], el[1], 2, v)) {
     position_x=v[0];
     position_y=v[1];
    }
   }
   if(el[0] == "BG") {
    int v[3];
    if(pattern_int_fields(el[0], el[1], 3, v)) {
     redb=v[0];
     greenb=v[1];
     blueb=v[2];
    }
   }
	if(el[0] == "SOURCE_RANGE") {
	 source_range=(el[1] == "LIMITED") ? 1 : 0;
	}
   // The frame tables hold MAX_FRAMES frames of MAX_DRAWS_PER_FRAME draws.
   // Once MAX_FRAMES frames are closed, frame == MAX_FRAMES and every later
   // frame line is dropped; a draw past the per-frame limit is dropped too.
   if(el[0] == "FRAME_NAME") {
    name=el[1];
    if(frame < MAX_FRAMES)
     arr_name[frame]=name;
   }
   if(el[0] == "FRAME") {
    int seconds=0; // malformed: zero, but the frame still closes
    pattern_int_field(el[0], el[1], seconds);
    if(frame < MAX_FRAMES) {
     arr_frame_time[frame]=seconds*1000;
     frame++;
     if(frame < MAX_FRAMES)
      n_draw[frame]=0;
    } else
     dropped_frames++;
   }
   if(el[0] == "FRAME_DURATION") {
    int seconds;
    if(pattern_int_field(el[0], el[1], seconds) && frame < MAX_FRAMES)
     arr_frame_duration[frame]=seconds*1000;
   }
   if(el[0] == "END") {
    if(frame < MAX_FRAMES && n_draw[frame] < MAX_DRAWS_PER_FRAME) {
     ofApp::set_values();
     n_draw[frame]++;
    } else
     dropped_draws++;
    dim1=dim2=0;
	source_range=0;
   }
  }
  if(dropped_frames)
   ofLogWarning("ofApp") << "Pattern file: " << dropped_frames
    << " FRAME lines past the " << static_cast<int>(MAX_FRAMES) << "-frame limit ignored";
  if(dropped_draws)
   ofLogWarning("ofApp") << "Pattern file: " << dropped_draws
    << " draws past the frame limit or the " << static_cast<int>(MAX_DRAWS_PER_FRAME)
    << "-draws-per-frame limit ignored";
  promoteToLinkDepth();
 }
  /* Start Patch RPI P4 */
	if (draw_type == "IMAGE") {
	 ofxRPI4Window::colorspace_on = 0;
	}else {
   ofxRPI4Window::colorspace_on = 1;
   loop_count=0; //reset counter
   previous_image = ""; 
  }
#if 1 
	if (ofxRPI4Window::shader_init && ofxRPI4Window::usesColourShader()) {
 //  ofxRPI4Window::rgb2ycbcr_shader();
   ofxRPI4Window::shader_init=0;
  }
  if (ofxRPI4Window::shader_init && ofxRPI4Window::is_std_DoVi) {

//  if (ofxRPI4Window::colorspace_on) ofxRPI4Window::dovi_pattern_shader();
 // else							     ofxRPI4Window::dovi_image_shader();
   ofApp::fbo_allocate(); //allocate framebuffer for DoVi background and patch
   ofApp::dovi_metadata_create(); // create dovi metadata fbo 
   ofxRPI4Window::shader_init=0; 
  }
#endif  
  previous_draw_type = draw_type;
  /* End Patch RPI P4 */
 image_save=tmp_dir+ofToString("running/")+ofToString(p_name)+".save";
 const char * save = image_save.c_str();
 ifstream s(save);
 if (s.good()) {
  save_images=1;
  s.close();
 }
}

/*
 ##########################################################
 #                           Draw                         #
 ##########################################################
*/
void ofApp::draw(){
 if(entered == 0)
  return;
 // The frame index and draw count both index the fixed frame tables.
 if(i < 0 || i >= MAX_FRAMES)
  i=0;
 int draws=n_draw[i];
 if(draws > MAX_DRAWS_PER_FRAME)
  draws=MAX_DRAWS_PER_FRAME;
 restoreBackground();
 for(to_draw=0;to_draw<draws;to_draw++) {
  char buffer[255];
  snprintf(buffer, sizeof(buffer),"Doing the frame %d and the Draw %d",i,to_draw);
  ofApp::log(buffer);
  snprintf(buffer, sizeof(buffer),"RGB: %d %d %d",arr_red[i][to_draw],arr_green[i][to_draw],arr_blue[i][to_draw]);
  ofApp::log(buffer);
  snprintf(buffer, sizeof(buffer),"Background: %d %d %d",arr_redbg[i][to_draw],arr_greenbg[i][to_draw],arr_bluebg[i][to_draw]);
  ofApp::log(buffer);
  snprintf(buffer, sizeof(buffer),"DrawType: %d",arr_draw[i][to_draw]);
  ofApp::log(buffer);
  if(arr_draw[i][to_draw] == 4) {
   snprintf(buffer, sizeof(buffer),"DrawImage: %s",arr_text[i][to_draw].c_str());
   ofApp::log(buffer);
  }
  if(arr_draw[i][to_draw] == 5) {
   snprintf(buffer, sizeof(buffer),"DrawImage: %s",arr_image[i][to_draw].c_str());
   ofApp::log(buffer);
  }
  snprintf(buffer, sizeof(buffer),"Dim: %d %d",arr_dim1[i][to_draw],arr_dim2[i][to_draw]);
  ofApp::log(buffer);
  snprintf(buffer, sizeof(buffer),"Resolution: %d",arr_resolution[i][to_draw]);
  ofApp::log(buffer);
  snprintf(buffer, sizeof(buffer),"Position: %d %d",arr_posx[i][to_draw],arr_posy[i][to_draw]);
  ofApp::log(buffer);

  snprintf(buffer, sizeof(buffer),"Bits: %d",arr_bits[i][to_draw]);
  ofApp::log(buffer);

  if(arr_draw[i][to_draw] == 0) 
   ::exit(0);
 /* Start Patch RPI P4 */
 //  ofApp::fbo_allocate(); //allocate framebuffer for DoVi background and patch


  
  ofApp::setBackground(arr_redbg[i][to_draw], arr_greenbg[i][to_draw], arr_bluebg[i][to_draw]);

  ofApp::setColor(arr_red[i][to_draw],arr_green[i][to_draw],arr_blue[i][to_draw]); 

  if(arr_draw[i][to_draw] !=  5) ofApp::shader_begin(0); //set for draw = 0
 /* End Patch RPI P4 */
  if(arr_draw[i][to_draw] ==  1)
   ofApp::rectangle();
  if(arr_draw[i][to_draw] ==  2)
   ofApp::circle();
  if(arr_draw[i][to_draw] ==  3)
   ofApp::triangle();
  if(arr_draw[i][to_draw] ==  4)
   ofApp::text();
  /* Start Patch RPI P4 */
  if(arr_draw[i][to_draw] != 5) ofApp::shader_end(0); //set for draw = 0
   if (arr_draw[i][to_draw] !=  5 && ofxRPI4Window::is_std_DoVi && !ofxRPI4Window::shader_init) ofApp::dovi_metadata_mux(); //draw dovi metadata muxed patch only if shader already initialized
  /* End Patch RPI P4 */
  if(arr_draw[i][to_draw] ==  5)
   ofApp::image();
  /* Start Patch RPI P4 */
  if (arr_draw[i][to_draw] ==  5 && ofxRPI4Window::is_std_DoVi && !ofxRPI4Window::shader_init) ofApp::dovi_metadata_mux(); //draw dovi metadata muxed with patch only if shader already initialized
   /* End Patch RPI P4 */
  if(last_frame_time == 0)
   last_frame_time=ofGetSystemTimeMicros();
 }
 if(save_images && i!=0 && !first_done)
  save_images=0;
 if (save_images) {
  first_done=1;
  //int n_frame=ofGetFrameNum();
  n_frame++;
  if(n_frame != 0 && n_frame > 3) {
   string movie_time=ofToString(arr_frame_time[i]);
   if(arr_frame_duration[i])
    movie_time=ofToString(arr_frame_duration[i]);
   movie_name=p_name;
   if(!m_name.empty())
    movie_name=m_name;
   //string image_name=tmp_dir+ofToString("/frames/Img_")+ofToString(movie_name)+",,,,"+ofToString(i)+"-"+arr_name[i]+",,,,"+movie_time+".png";
   string image_name_tmp=tmp_dir+ofToString("/tmp/")+ofToString(i+1)+"-"+arr_name[i]+",,,,"+movie_time+".png";
   string image_name=tmp_dir+ofToString("/frames/")+ofToString(i+1)+"-"+arr_name[i]+",,,,"+movie_time+".png";
   const char * c = image_name.c_str();
   ifstream p(c);
   if(!p.good()) {
    img.grabScreen(0,0,ofGetWindowWidth(),ofGetWindowHeight());
	ofApp::YCbCr2RGB();
//	dovi_rpu_inject();
//ofApp::dovi_dump();
//	ofApp::dovi_metadata_inject(ofxRPI4Window::bit_depth);
	// to_draw is one past the last draw here, so a full frame has no slot.
	if( img.isAllocated() && to_draw < MAX_DRAWS_PER_FRAME ){
 
	  img.draw(arr_posx[i][to_draw],arr_posy[i][to_draw],arr_dim1[i][to_draw],arr_dim2[i][to_draw]);
	}
	img.save(image_name_tmp);
    rename(image_name_tmp.c_str(),image_name.c_str());
   } else
    p.close();
  }
 }
 if(arr_frame_time[i] != 0) {
  unsigned long long diff=ofGetSystemTimeMicros()-last_frame_time;
  if(diff > arr_frame_time[i]) {
   i++;
   last_frame_time=0;
   n_frame=0;
  }
 }


 if(i< frame)
  ofApp::log("\n");
 if(i == frame) {
  // Seamless loop: restart from frame 0 using already-parsed draw lists.
  // Setting open_file=1 re-parsed operations.txt every cycle and combined
  // with a trailing empty FRAME produced a visible flash on AVS/diagseq
  // restarts. New patterns still force open_file via the return-file path.
  i=0;
  last_frame_time=0;
  save_images=0;
  if(first_done) {
   unlink(image_save.c_str());
   //string image_done=tmp_dir+ofToString("/frames/Img_")+ofToString(movie_name)+",,,,.done";
   string image_done=tmp_dir+ofToString("/frames/done");
   const char * save_done = image_done.c_str();
   std::ofstream outfile (save_done);
   outfile << movie_name << std::endl;
   outfile.close();
   first_done=0;
  }
 }

}


/*
 ##########################################################
 #                        Set Values                      #
 ##########################################################
*/
void ofApp::set_values () {
 int draw_num=0;
 if(draw_type == "RECTANGLE") draw_num=1;
 if(draw_type == "CIRCLE")    draw_num=2;
 if(draw_type == "TRIANGLE")  draw_num=3;
 if(draw_type == "TEXT")      draw_num=4;
 if(draw_type == "IMAGE")     draw_num=5;
 // update() only calls this with a free slot; never write outside the tables.
 if(frame < 0 || frame >= MAX_FRAMES || n_draw[frame] < 0 || n_draw[frame] >= MAX_DRAWS_PER_FRAME)
  return;
 arr_text[frame][n_draw[frame]]=text_to_write;
 arr_red[frame][n_draw[frame]]=red;
 arr_green[frame][n_draw[frame]]=green;
 arr_blue[frame][n_draw[frame]]=blue;
 arr_redbg[frame][n_draw[frame]]=redb;
 arr_greenbg[frame][n_draw[frame]]=greenb;
 arr_bluebg[frame][n_draw[frame]]=blueb;
 arr_draw[frame][n_draw[frame]]=draw_num;
 arr_dim1[frame][n_draw[frame]]=dim1;
 arr_dim2[frame][n_draw[frame]]=dim2;
 arr_posx[frame][n_draw[frame]]=position_x;
 arr_posy[frame][n_draw[frame]]=position_y;
 arr_resolution[frame][n_draw[frame]]=resolution;
 arr_image[frame][n_draw[frame]]=img_file;
 arr_rotate[frame][n_draw[frame]]=img_rotate;
 /* Start Patch RPI P4 */
 arr_bits[frame][n_draw[frame]]=bits;
 arr_source_max[frame][n_draw[frame]]=source_max;
 arr_source_range[frame][n_draw[frame]]=source_range;
 arr_source_max_set[frame][n_draw[frame]]=source_max_set;
 ofxRPI4Window::bit_depth=bits;
 if (!usesDolbyVisionTransport())
  ofxRPI4Window::avi_info.max_bpc = bits;
 /* End Patch RPI P4 */
}

/*
 ##########################################################
 #                       Rectangle                        #
 ##########################################################
*/
void ofApp::rectangle () {
 if(arr_posx[i][to_draw] == -1) {
  arr_posx[i][to_draw]=(ofGetWindowWidth()-arr_dim1[i][to_draw])/2;
  arr_posy[i][to_draw]=(ofGetWindowHeight()-arr_dim2[i][to_draw])/2;
 }
 ofDrawRectangle(arr_posx[i][to_draw],arr_posy[i][to_draw],arr_dim1[i][to_draw],arr_dim2[i][to_draw]);
}
 
/*
 ##########################################################
 #                       Circle                           #
 ##########################################################
*/
void ofApp::circle() {
 ofSetCircleResolution(arr_resolution[i][to_draw]);
 if(arr_posx[i][to_draw] == -1) {
  arr_posx[i][to_draw]=ofGetWindowWidth()/2;
  arr_posy[i][to_draw]=ofGetWindowHeight()/2;
 }
 ofDrawCircle(arr_posx[i][to_draw],arr_posy[i][to_draw],arr_dim1[i][to_draw]);
}

/*
 ##########################################################
 #                       Triangle                         #
 ##########################################################
*/
void ofApp::triangle() {
 if(arr_posx[i][to_draw] == -1) {
  arr_posx[i][to_draw]=ofGetWindowWidth()/2;
  arr_posy[i][to_draw]=ofGetWindowHeight()/2;
 }
 ofDrawTriangle(arr_posx[i][to_draw],arr_posy[i][to_draw]-arr_dim1[i][to_draw],arr_posx[i][to_draw]-arr_dim1[i][to_draw],arr_posy[i][to_draw]+arr_dim1[i][to_draw],arr_posx[i][to_draw]+arr_dim1[i][to_draw],arr_posy[i][to_draw]+arr_dim1[i][to_draw]);
}

/*
 ##########################################################
 #                         Text                           #
 ##########################################################
*/
void ofApp::text() {
 myfont.load(text_font,arr_dim1[i][to_draw]);
 int width=myfont.stringWidth(arr_text[i][to_draw]);
 //int height=myfont.stringHeight(arr_text[i][to_draw]);
 if(arr_posx[i][to_draw] == -1) {
  arr_posx[i][to_draw]=(ofGetWindowWidth()-width)/2;
  arr_posy[i][to_draw]=ofGetWindowHeight()/2;
 }
 // The colour shader emits the solid code for every fragment it shades, so
 // without the glyph mask each character becomes a filled box (YCbCr, and
 // 10-bit RGB since usesColourShader() covers it). Standard DV uses its own
 // pattern shader and is unchanged.
 bool glyph_mask=!ofxRPI4Window::shader_init && ofxRPI4Window::usesColourShader();
 if(glyph_mask) ofxRPI4Window::shader.setUniform1i("is_text",1);
 myfont.drawString(arr_text[i][to_draw],arr_posx[i][to_draw],arr_posy[i][to_draw]);
 if(glyph_mask) ofxRPI4Window::shader.setUniform1i("is_text",0);
}

/*
 ##########################################################
 #                         Image                          #
 ##########################################################
*/
void ofApp::image() {
 if(arr_posx[i][to_draw] == -1) {
  arr_posx[i][to_draw]=(ofGetWindowWidth()-arr_dim1[i][to_draw])/2;
  arr_posy[i][to_draw]=(ofGetWindowHeight()-arr_dim2[i][to_draw])/2;
 }
 if(ofxRPI4Window::is_std_DoVi) ofApp::dovi_image_background();
 /* Start Patch RPI P4 */
 if (ofxRPI4Window::avi_info.max_bpc == 10 && ofxRPI4Window::isHDR) {
  if (previous_image != arr_image[i][to_draw] || loop_count < 2) { //needs to load each new image twice to allow time to load shader
  float_img.clear();
  float_img.load(arr_image[i][to_draw]);
  float_img.rotate90(arr_rotate[i][to_draw]);
  normalizeImageSourcePixels(arr_source_range[i][to_draw]);

  float_img.getTexture().setTextureMinMagFilter(GL_NEAREST, GL_NEAREST); //set pixel precision
  loop_count++;
  }
  ofSet10bitColor(1023,1023,1023,1023);
//  float_img.update();  //update here no necessary,  occurs in both load and rotate90 routines 
  ofApp::shader_begin(1); //set for image = 1
  float_img.draw(arr_posx[i][to_draw],arr_posy[i][to_draw],arr_dim1[i][to_draw],arr_dim2[i][to_draw]);
  ofApp::shader_end(1); //set for image = 1
 /* End Patch RPI P4 */
 } else {
  if (previous_image != arr_image[i][to_draw] || loop_count < 2) { //needs to load each new image twice to allow time to load shader
    img.clear();
    img.load(arr_image[i][to_draw]);
    img.rotate90(arr_rotate[i][to_draw]);
    normalizeImageSourcePixels(arr_source_range[i][to_draw]);
  //img.update(); //update here no necessary,  occurs in both load and rotate90 routines 
    img.getTexture().setTextureMinMagFilter(GL_NEAREST, GL_NEAREST); //set pixel precision
	loop_count++;
  }
  ofSetColor(255,255,255,255);
  /* Start Patch RPI P4 */
  ofApp::shader_begin(1); //set for image = 1
  /* End Patch RPI P4 */
  img.draw(arr_posx[i][to_draw],arr_posy[i][to_draw],arr_dim1[i][to_draw],arr_dim2[i][to_draw]); 
  /* Start Patch RPI P4 */
  ofApp::shader_end(1); //set for image = 1
  /* End Patch RPI P4 */
 
 }
 previous_image = arr_image[i][to_draw]; 
}

/*
 ##########################################################
 #                          Log                           #
 ##########################################################
*/
void ofApp::log(std::string str) {
  return;
  ifstream f(DOLOG);
  if (f.good()) {
   f.close();
  } else {
   f.close();
   return;
  }   
  std::cout << "[" << boost::posix_time::microsec_clock::local_time().time_of_day().total_milliseconds() << "]: " << str << std::endl;
}

/*
 ##########################################################
 #                   Set Background                       #
 ##########################################################
*/
void ofApp::clearBackground(int red, int green, int blue, int maximum) {
 background_color[0]=ofClamp(red,0,maximum)/static_cast<float>(maximum);
 background_color[1]=ofClamp(green,0,maximum)/static_cast<float>(maximum);
 background_color[2]=ofClamp(blue,0,maximum)/static_cast<float>(maximum);
 restoreBackground();
}

void ofApp::restoreBackground() {
 // The four-float clear bypasses byte ofColor. Replay it after OF's auto-clear
 // so a draw with BG=-1 retains the last exact surround across frames.
 ofClear(background_color[0]*255.0f,background_color[1]*255.0f,
         background_color[2]*255.0f,background_color[3]*255.0f);
}

void ofApp::setBackground(int redbg, int greenbg, int bluebg) {
 if(arr_redbg[i][to_draw] == -1) return;
 redbg=normalizeSourceValue(redbg,arr_source_range[i][to_draw]);
 greenbg=normalizeSourceValue(greenbg,arr_source_range[i][to_draw]);
 bluebg=normalizeSourceValue(bluebg,arr_source_range[i][to_draw]);
 // HDR BITS=12 uses a float surface; its neutral chroma is 2048/4095.
 // Standard DV keeps its separate source domain and tunnel background path.
 int depth=ofxRPI4Window::bit_depth;
 if(depth != 10 && depth != 12) depth=8;
 int maximum=(1 << depth)-1;
 if(ofxRPI4Window::avi_info.output_format != 0 || ofxRPI4Window::is_std_DoVi) {
  YCbCr bg=RGB2YCbCr(RGB(redbg,greenbg,bluebg),depth,
      encodeColorimetry(),ofxRPI4Window::avi_info.rgb_quant_range);
  if(ofxRPI4Window::avi_info.output_format == 1)
   clearBackground(bg.Cb,bg.Cr,bg.Y,maximum); // YCbCr444 carries luminance last.
  if(ofxRPI4Window::avi_info.output_format == 2)
   clearBackground(bg.Y,bg.Cb,bg.Cr,maximum);
  if(ofxRPI4Window::is_std_DoVi && ofxRPI4Window::colorspace_on)
   ofApp::setDoViBackground(redbg,greenbg,bluebg);
 } else {
  clearBackground(redbg,greenbg,bluebg,maximum);
 }
}

/*
 ##########################################################
 #                     Set Color                          #
 ##########################################################
*/
void ofApp::setColor(int red, int green, int blue) {
 red=normalizeSourceValue(red,arr_source_range[i][to_draw]);
 green=normalizeSourceValue(green,arr_source_range[i][to_draw]);
 blue=normalizeSourceValue(blue,arr_source_range[i][to_draw]);
 if(ofxRPI4Window::is_std_DoVi && ofxRPI4Window::colorspace_on) {
  dv_source_max=arr_source_max[i][to_draw];
  if(dv_source_max != 255 && dv_source_max != 1023 && dv_source_max != 4095)
   dv_source_max=255;
  dv_source_red=ofClamp(red,0,dv_source_max);
  dv_source_green=ofClamp(green,0,dv_source_max);
  dv_source_blue=ofClamp(blue,0,dv_source_max);
  // Geometry still uses the 8-bit framebuffer. The standard-DV shader
  // consumes the unquantized source integers above and emits packed bytes.
  ofSetColor(255,255,255,255);
  return;
 }
 // OF style colours are bytes. Solid shaders consume these codes instead.
 int maximum=(1 << ofxRPI4Window::bit_depth)-1;
 solid_red=ofClamp(red,0,maximum);
 solid_green=ofClamp(green,0,maximum);
 solid_blue=ofClamp(blue,0,maximum);
 if(ofxRPI4Window::usesColourShader()) ofSetColor(255,255,255,255);
 else ofSetColor(red,green,blue);
}

int ofApp::normalizeSourceValue(int value, int source_range_mode) {
 if(ofxRPI4Window::avi_info.output_format != 0)
  return value;
 // Standard DV source codes are already the 12-bit values consumed by
 // the tunnel packer. Expanding them here would destroy patch precision.
 if(ofxRPI4Window::isDoVi || ofxRPI4Window::is_std_DoVi)
  return value;
 if(ofxRPI4Window::avi_info.rgb_quant_range != 1)
  return value;
 int bit_depth=ofxRPI4Window::bit_depth;
 int shift=bit_depth - 8;
 int limited_min=16 << shift;
 int limited_span=219 << shift;
 int max_value=(1 << bit_depth) - 1;
 /*
  * Passthrough (patched vc4, see ofxRPI4Window::rgbLimitedPassthrough):
  * no CSC after the framebuffer, so SOURCE_RANGE=LIMITED wire codes go out
  * as drawn and full-range sources are compressed here, exactly.
  */
 if(ofxRPI4Window::rgbLimitedPassthrough()) {
  if(source_range_mode == 1)
   return value;
  /* Out-of-range full-range input clamps to framebuffer black/white here;
   * the legacy Limited expansion path below historically leaves them
   * untouched for the kernel CSC to fold. */
  if(value < 0)
   value=0;
  if(value > max_value)
   value=max_value;
  return limited_min + (int)(((long long)value * limited_span + max_value / 2) / max_value);
 }
 if(source_range_mode != 1)
  return value;
 /*
  * The vc4 HDMI CSC compresses the full-range RGB framebuffer to the
  * configured Limited wire range. SOURCE_RANGE=LIMITED values are wire
  * codes, so expand them to the full framebuffer domain first. Passing
  * code 16 through unchanged would make the CSC output about code 30 and
  * visibly lift black.
  */
 int normalized=(int)(((long long)(value - limited_min) * max_value +
                       limited_span / 2) / limited_span);
 if(normalized < 0)
  normalized=0;
 if(normalized > max_value)
  normalized=max_value;
 return normalized;
}

void ofApp::normalizeImageSourcePixels(int source_range_mode) {
 if(ofxRPI4Window::avi_info.output_format != 0)
  return;
 if(ofxRPI4Window::isDoVi || ofxRPI4Window::is_std_DoVi)
  return;
 if(ofxRPI4Window::avi_info.rgb_quant_range != 1)
  return;
 /* Passthrough: studio-range texels are already wire codes; full-range
    texels are compressed here as vc4 no longer does it. */
 if(ofxRPI4Window::rgbLimitedPassthrough()) {
  if(source_range_mode == 1)
   return;
  if(ofxRPI4Window::avi_info.max_bpc == 10 && ofxRPI4Window::isHDR) {
   ofFloatPixels &pixels=float_img.getPixels();
   int channels=pixels.getNumChannels();
   int color_channels=(channels == 2) ? 1 : std::min(3,channels);
   float *data=pixels.getData();
   size_t pixel_count=(size_t)pixels.getWidth() * pixels.getHeight();
   for(size_t pixel=0;pixel<pixel_count;pixel++) {
    for(int channel=0;channel<color_channels;channel++) {
     float value=ofClamp(data[pixel*channels+channel],0.0f,1.0f);
     data[pixel*channels+channel]=(16.0f + value * 219.0f) / 255.0f;
    }
   }
   float_img.update();
  } else {
   ofPixels &pixels=img.getPixels();
   int channels=pixels.getNumChannels();
   int color_channels=(channels == 2) ? 1 : std::min(3,channels);
   unsigned char *data=pixels.getData();
   size_t pixel_count=(size_t)pixels.getWidth() * pixels.getHeight();
   for(size_t pixel=0;pixel<pixel_count;pixel++) {
    for(int channel=0;channel<color_channels;channel++) {
     int value=data[pixel*channels+channel];
     data[pixel*channels+channel]=(unsigned char)(16 + (value * 219 + 127) / 255);
    }
   }
   img.update();
  }
  return;
 }
 if(source_range_mode != 1)
  return;

 /*
  * IMAGE textures bypass setColor(), so their studio-range texels need the
  * same expansion as rectangle patches before vc4 applies its framebuffer
  * Full -> wire Limited CSC. Values below 16 and above 235 cannot survive
  * that CSC and are intentionally clamped to framebuffer black/white.
  */
 if(ofxRPI4Window::avi_info.max_bpc == 10 && ofxRPI4Window::isHDR) {
  ofFloatPixels &pixels=float_img.getPixels();
  int channels=pixels.getNumChannels();
  int color_channels=(channels == 2) ? 1 : std::min(3,channels);
  float *data=pixels.getData();
  size_t pixel_count=(size_t)pixels.getWidth() * pixels.getHeight();
  const float limited_min=16.0f / 255.0f;
  const float limited_scale=255.0f / 219.0f;
  for(size_t pixel=0;pixel<pixel_count;pixel++) {
   for(int channel=0;channel<color_channels;channel++) {
    float normalized=(data[pixel*channels+channel] - limited_min) * limited_scale;
    data[pixel*channels+channel]=ofClamp(normalized,0.0f,1.0f);
   }
  }
  float_img.update();
 } else {
  ofPixels &pixels=img.getPixels();
  int channels=pixels.getNumChannels();
  int color_channels=(channels == 2) ? 1 : std::min(3,channels);
  unsigned char *data=pixels.getData();
  size_t pixel_count=(size_t)pixels.getWidth() * pixels.getHeight();
  for(size_t pixel=0;pixel<pixel_count;pixel++) {
   for(int channel=0;channel<color_channels;channel++) {
    int value=data[pixel*channels+channel];
    int normalized=((value - 16) * 255 + 219 / 2) / 219;
    data[pixel*channels+channel]=(unsigned char)ofClamp(normalized,0,255);
   }
  }
  img.update();
 }
}
#if 0
/*
 ##########################################################
 #                       Shader Begin                     #
 ##########################################################
*/
void ofApp::shader_begin(int is_image) {
 if ((!ofxRPI4Window::shader_init && ofxRPI4Window::avi_info.output_format != 0) || (!ofxRPI4Window::shader_init && ofxRPI4Window::is_std_DoVi) || (!ofxRPI4Window::shader_init && ofxRPI4Window::isDoVi && !ofxRPI4Window::is_std_DoVi && ofxRPI4Window::avi_info.output_format == 0 && ofxRPI4Window::avi_info.rgb_quant_range == 2)) {
  if (is_image) { 
	if (ofxRPI4Window::avi_info.max_bpc == 10 && ofxRPI4Window::isHDR) float_img.getTexture().bind();
	else 															         img.getTexture().bind();
  }
  if (ofxRPI4Window::is_std_DoVi && ofxRPI4Window::bit_depth == 10) fbo10.begin();
  if (ofxRPI4Window::is_std_DoVi && ofxRPI4Window::bit_depth == 8) fbo8.begin();  
  ofxRPI4Window::shader.begin();
  if (ofxRPI4Window::is_std_DoVi) {
	ofxRPI4Window::shader.setUniform2f("resolution", ofGetWindowWidth(), ofGetWindowHeight());
	if (ofxRPI4Window::dv_profile == 1) {
      ofxRPI4Window::shader.setUniform3f("coeffs_num",0.2627, 0.6780, 0.0593); //BT2020
	  ofxRPI4Window::shader.setUniform3f("coeffs_div",1.8556, 1.5748, 0.5); //BT2020
	}
	if (ofxRPI4Window::dv_profile == 2) {
	  ofxRPI4Window::shader.setUniform3f("coeffs_num",0.2126, 0.7152, 0.0722); //BT709
	  ofxRPI4Window::shader.setUniform3f("coeffs_div", 1.8814, 1.4746, 0.5); //BT709
	}
  }	else {
    ofxRPI4Window::shader.setUniform1i("bits", ofxRPI4Window::bit_depth);
    ofxRPI4Window::shader.setUniform1i("colorimetry", ofxRPI4Window::avi_info.colorimetry);
		ofxRPI4Window::shader.setUniform2f("resolution", ofGetWindowWidth(), ofGetWindowHeight());
    ofxRPI4Window::shader.setUniform1i("color_format", ofxRPI4Window::avi_info.output_format);
    ofxRPI4Window::shader.setUniform1i("rgb_quant_range", ofxRPI4Window::avi_info.rgb_quant_range);  
    ofxRPI4Window::shader.setUniform1i("is_image", is_image);

  }
 }
} 
#endif
#if 1
/*
 ##########################################################
 #                       Shader Begin                     #
 ##########################################################
*/
void ofApp::shader_begin(int is_image) {
 if (!ofxRPI4Window::shader_init && (ofxRPI4Window::usesColourShader() || ofxRPI4Window::is_std_DoVi)) {
  if (is_image) { 
	if (ofxRPI4Window::avi_info.max_bpc == 10 && ofxRPI4Window::isHDR) float_img.getTexture().bind();
	else 															         img.getTexture().bind();
  }
  if (ofxRPI4Window::is_std_DoVi && ofxRPI4Window::bit_depth == 10) fbo10.begin();
  if (ofxRPI4Window::is_std_DoVi && ofxRPI4Window::bit_depth == 8) fbo8.begin();  
  ofxRPI4Window::shader.begin();
  if (ofxRPI4Window::is_std_DoVi) {
	ofxRPI4Window::shader.setUniform2f("resolution", ofGetWindowWidth(), ofGetWindowHeight());
	// Standard DV packs original 8/10/12-bit source codes into the tunnel.
	// Keep this source domain separate from the SDR/HDR link-depth uniforms below.
	ofxRPI4Window::shader.setUniform3f("source_rgb",
		static_cast<float>(dv_source_red),
		static_cast<float>(dv_source_green),
		static_cast<float>(dv_source_blue));
	ofxRPI4Window::shader.setUniform1i("source_max",dv_source_max);
 	if (ofxRPI4Window::dv_profile == 2) {
	  ofxRPI4Window::shader.setUniform3f("coeffs_num",0.2126, 0.7152, 0.0722); //BT709
	  ofxRPI4Window::shader.setUniform3f("coeffs_div",1.8556, 1.5748, 0.5); //BT709
	}
	if (ofxRPI4Window::dv_profile == 1) {
      ofxRPI4Window::shader.setUniform3f("coeffs_num",0.2627, 0.6780, 0.0593); //BT2020
	  ofxRPI4Window::shader.setUniform3f("coeffs_div", 1.8814, 1.4746, 0.5); //BT2020
	}

  }	else {
	int scalar1;
	int scalar2;

	// Always upload a matrix: an unset coeffs_num leaves Y at 0. Same
	// colorimetry and range rules as the CPU path (RGB2YCbCr).
	YCbCrCoeffs k = YCbCrCoeffsForColorimetry(encodeColorimetry());
	ofxRPI4Window::shader.setUniform3f("coeffs_num", k.Kr, k.Kg, k.Kb);
	ofxRPI4Window::shader.setUniform3f("coeffs_div", k.d, k.e, 0.5);
	int shift = ofxRPI4Window::bit_depth - 8;
	YCbCrChromaScale(ofxRPI4Window::bit_depth, ofxRPI4Window::avi_info.rgb_quant_range, scalar1, scalar2);
	int offset = 128 << shift;
	int normalizer = (256 << shift) - 1;
	int scale = normalizer;

	ofxRPI4Window::shader.setUniform1i("scalar1", scalar1);
    ofxRPI4Window::shader.setUniform1i("scalar2", scalar2);
    ofxRPI4Window::shader.setUniform1i("offset", offset);
    ofxRPI4Window::shader.setUniform1i("scale", scale);
    ofxRPI4Window::shader.setUniform1i("normalizer", normalizer);
    ofxRPI4Window::shader.setUniform1i("color_format", ofxRPI4Window::avi_info.output_format);
    ofxRPI4Window::shader.setUniform1i("rgb_quant_range", ofxRPI4Window::avi_info.rgb_quant_range);
    ofxRPI4Window::shader.setUniform1i("bits", ofxRPI4Window::bit_depth);
    ofxRPI4Window::shader.setUniform1i("is_image", is_image);
    ofxRPI4Window::shader.setUniform3i("source_codes",solid_red,solid_green,solid_blue);
    ofxRPI4Window::shader.setUniform1i("source_normalizer",normalizer);
    ofxRPI4Window::shader.setUniform1i("is_text",0);

  }
 }
} 
#endif
/*
 ##########################################################
 #                        Shader End                      #
 ##########################################################
*/
void ofApp::shader_end(int is_image) {
 if (!ofxRPI4Window::shader_init && (ofxRPI4Window::usesColourShader() || ofxRPI4Window::is_std_DoVi)) {
  ofxRPI4Window::shader.end();

  if (is_image) { 
	if (ofxRPI4Window::avi_info.max_bpc == 10 && ofxRPI4Window::isHDR) float_img.getTexture().unbind();
    else 															         img.getTexture().unbind();
  }
  if (ofxRPI4Window::is_std_DoVi && ofxRPI4Window::bit_depth == 10) fbo10.end();
  if (ofxRPI4Window::is_std_DoVi && ofxRPI4Window::bit_depth == 8) fbo8.end();
 }		
}

 
void ofApp::YCbCr2RGB(){
	if (ofxRPI4Window::avi_info.output_format != 0) {
		int Y, Cb, Cr;
		//Getting pointer to pixel array of image
		unsigned char *pixels = img.getPixels().getData();
		//Calculate number of pixel components
		int width = img.getPixels().getWidth();
		int height = img.getPixels().getHeight();
		int channels = img.getPixels().getNumChannels();
		//Modify pixel array
		for (int y=0; y<height; y++) {
			for (int x=0; x<width; x++) {
        
				//Read pixel (x,y) color components
				int index = channels * (x + width * y);

				if ( ofxRPI4Window::avi_info.output_format == 1) { //YCbCr444
					Cb = pixels[ index ];
					Cr = pixels[ index + 1 ];
					Y = pixels[ index + 2 ];
				}	
				if ( ofxRPI4Window::avi_info.output_format == 2) { 	//YCbCr422		
					Y = pixels[ index ];
					Cb = pixels[ index + 1 ];
					Cr = pixels[ index + 2 ];
				}

				YCbCr data = YCbCr(Y,Cb,Cr);
				RGB rgb = YCbCrToRGB(data,bits,encodeColorimetry(), ofxRPI4Window::avi_info.rgb_quant_range);
				//Set red 
				pixels[ index ] = rgb.R;
				//Set green 
				pixels[ index + 1 ] = rgb.G;
				//Set blue 
				pixels[ index + 2 ] = rgb.B;
			}
		}
		//Calling img.update() to apply changes
		img.update();
	}
}


int ofApp::dv_map_mode=2;
int ofApp::link_bpc=0;

/*
 * One source code in the [0, from_max] domain as the code a to_bits surface
 * carries. Full-range RGB maps endpoint to endpoint, Round[c x max_to /
 * max_from]; studio-range and Y'CbCr codes keep their place on the code
 * grid, Round[c x 2^(to-from)] (BT.2100 Table 9 / BT.709 n-bit coding), so
 * 8-bit 16/235 land on 10-bit 64/940 and 12-bit 2011 on 10-bit 503.
 */
int ofApp::promoteCode(int code, int from_max, int to_bits, int full_range) {
 int to_max=(1 << to_bits)-1;
 if(from_max == to_max) return code;
 if(code < 0) return code;
 if(code > from_max) code=from_max;
 if(full_range)
  return (int)(((long long)code * to_max + from_max / 2) / from_max);
 int from_bits=(from_max == 4095) ? 12 : (from_max == 1023) ? 10 : 8;
 if(to_bits >= from_bits) return code << (to_bits - from_bits);
 int shift=from_bits - to_bits;
 int v=(code + (1 << (shift-1))) >> shift;
 return (v > to_max) ? to_max : v;
}

/*
 * Draw every solid of the pattern at the link depth. A pattern authored at a
 * different depth (BITS=8 windows, G1 plates, 12-bit SOURCE_MAX=4095 codes on
 * a 10-bit link) was drawn at its own depth: an 8-bit surface left the vc4
 * pipeline to widen 8-bit codes for a 10-bit link, and 12-bit codes on a
 * 10-bit surface saturated. Converting the codes here keeps the framebuffer,
 * and so the cable, on the exact link code. Images keep their own surface.
 * The standard DV tunnel packs its own source domain and is never touched.
 */
void ofApp::promoteToLinkDepth() {
 if(ofxRPI4Window::is_std_DoVi) return;
 if(link_bpc < 10) return;
 int last=(frame < MAX_FRAMES) ? frame : MAX_FRAMES-1;
 for(int f=0;f<=last;f++)
  for(int d=0;d<n_draw[f] && d<MAX_DRAWS_PER_FRAME;d++)
   if(arr_draw[f][d] == 5) return;
 const int target=10;
 int promoted=0;
 for(int f=0;f<=last;f++) {
  for(int d=0;d<n_draw[f] && d<MAX_DRAWS_PER_FRAME;d++) {
   int b=arr_bits[f][d];
   if(b != 8 && b != 10) continue;
   int from_max=(1 << b)-1;
   if(arr_source_max_set[f][d] && arr_source_max[f][d] != from_max &&
      (arr_source_max[f][d] == 255 || arr_source_max[f][d] == 1023 || arr_source_max[f][d] == 4095))
    from_max=arr_source_max[f][d];
   if(from_max == (1 << target)-1) continue;
   int full=(ofxRPI4Window::avi_info.output_format == 0 && arr_source_range[f][d] == 0) ? 1 : 0;
   arr_red[f][d]=promoteCode(arr_red[f][d],from_max,target,full);
   arr_green[f][d]=promoteCode(arr_green[f][d],from_max,target,full);
   arr_blue[f][d]=promoteCode(arr_blue[f][d],from_max,target,full);
   if(arr_redbg[f][d] != -1) {
    arr_redbg[f][d]=promoteCode(arr_redbg[f][d],from_max,target,full);
    arr_greenbg[f][d]=promoteCode(arr_greenbg[f][d],from_max,target,full);
    arr_bluebg[f][d]=promoteCode(arr_bluebg[f][d],from_max,target,full);
   }
   arr_bits[f][d]=target;
   arr_source_max[f][d]=(1 << target)-1;
   promoted++;
  }
 }
 if(!promoted) return;
 ofxRPI4Window::bit_depth=target;
 if(!usesDolbyVisionTransport())
  ofxRPI4Window::avi_info.max_bpc=target;
}
int ofApp::dv_minpq=62;
int ofApp::dv_maxpq=3696;
int ofApp::dv_diagonal=42;
int ofApp::dv_color_space=0;

/*
 ##########################################################
 #                   Update DoVi Metadata                 #
 ##########################################################
*/
//struct ofApp::dv_metadata ofApp::dovi_metadata_update() {
void ofApp::dovi_metadata_update() {

	int crc;
	// Classic clients such as HCFR do not select a Dolby Vision mapping mode.
	// Preserve the mode loaded from PGenerator.conf instead of silently
	// converting the user's Absolute selection to Relative on the wire.
	int dv_metadata_map_mode = dv_map_mode;
	if (dv_metadata_map_mode < 0 || dv_metadata_map_mode > 2) dv_metadata_map_mode = 2;
	
	if (dv_map_mode != dv_metadata.dv_map_mode || 
	    dv_minpq != dv_metadata.dv_minpq || 
		dv_maxpq != dv_metadata.dv_maxpq ||
		dv_diagonal != dv_metadata.dv_diagonal ||
		dv_color_space != dv_metadata.dv_color_space) dv_meta_update = 1; 
		
	/* DV Profile 8.1 */	
	if (ofxRPI4Window::dv_profile == 1) {

		if (dv_meta_update) {	
			/* Source signal color space, 0=YCbCr, 1=RGB, 2=IPT, 3=Reserved */
			dv_metadata.dv_meta8_1[66] = dv_color_space & 0xff;
			/* Source display minPQ, maxPQ(in 12-bit PQ encoding) and diagonal */
			/* The value shall be in the range of 0 to 4095, inclusive. If source_min_PQ is not present, it shall be inferred to be 62 */
			dv_metadata.dv_meta8_1[69] = (dv_minpq  >> 8) & 0xff;
			dv_metadata.dv_meta8_1[70] = dv_minpq & 0xff;
			/* The value shall be in the range of 0 to 4095, inclusive. If source_max_PQ is not present, it shall be inferred to be 3696 */			
			dv_metadata.dv_meta8_1[71] = (dv_maxpq >> 8) & 0xff;
			dv_metadata.dv_meta8_1[72] = dv_maxpq & 0xff;	
			/* source_diagonal indicates the diagonal size of source display in inch. The value shall be in the range of 0 to 1023, inclusive. If source_diagonal is not present, it shall be inferred to be 42 */
			dv_metadata.dv_meta8_1[73] = (dv_diagonal >> 8) & 0xff;
			dv_metadata.dv_meta8_1[74]	= dv_diagonal & 0xff;
			
			/* DV Mapping mode (Perceptual = 0,Absolute(Verify) = 1, Relative(Calibrate) = 2, Unknown=3, None = 256, // 0x00000100) */
			dv_metadata.dv_meta8_1[92] = dv_metadata_map_mode & 0xff;
			
			/* Level 1 ext metadata block -- Current Scene minPQ, maxPQ, avgPQ(in 12-bit PQ encoding) */
			/* The value shall be in the range of 0 to 4095, inclusive. If min_PQ is not present, it shall be inferred to be equal to the value of source_min_PQ */
			dv_metadata.dv_meta8_1[81] = (dv_minpq  >> 8) & 0xff;
			dv_metadata.dv_meta8_1[82] = dv_minpq & 0xff;
			/* The value shall be in the range of 0 to 4095, inclusive. If max_PQ is not present, it shall be inferred to be equal to the value of source_max_PQ */
			dv_metadata.dv_meta8_1[83] = (dv_maxpq >> 8) & 0xff;
			dv_metadata.dv_meta8_1[84] = dv_maxpq & 0xff;
			/* The value shall be in the range of 0 to 4095, inclusive. If avg_PQ is not present, it shall be inferred to be equal to the value of (source_min_PQ + source_max_PQ)/2 */
			dv_metadata.dv_meta8_1[85] = (((dv_minpq + dv_maxpq)/2) >> 8) & 0xff;
			dv_metadata.dv_meta8_1[86] = ((dv_minpq + dv_maxpq)/2) & 0xff;
	
			crc = ofApp::crc32mpeg(dv_metadata.dv_meta8_1,124);
 
			dv_metadata.dv_meta8_1[124] = crc>>24;
			dv_metadata.dv_meta8_1[125] = (crc>>16)&0xff;
			dv_metadata.dv_meta8_1[126] = (crc>>8)&0xff;
			dv_metadata.dv_meta8_1[127] =crc&0xff;
			dv_meta_update = 0;
		}	
	}
	/* DV Profile 8.2 */
	if (ofxRPI4Window::dv_profile == 2) { 

		if (dv_meta_update) {
			/* Source signal color space, 0=YCbCr, 1=RGB, 2=IPT, 3=Reserved */
			dv_metadata.dv_meta8_2[66] = dv_color_space & 0xff;
			/* Source display minPQ, maxPQ(in 12-bit PQ encoding) and diagonal */
			/* The value shall be in the range of 0 to 4095, inclusive. If source_min_PQ is not present, it shall be inferred to be 62 */
			dv_metadata.dv_meta8_2[69] = (dv_minpq  >> 8) & 0xff;
			dv_metadata.dv_meta8_2[70] = dv_minpq & 0xff;
			/* The value shall be in the range of 0 to 4095, inclusive. If source_max_PQ is not present, it shall be inferred to be 3696 */			
			dv_metadata.dv_meta8_2[71] = (dv_maxpq >> 8) & 0xff;
			dv_metadata.dv_meta8_2[72] = dv_maxpq & 0xff;
			/* source_diagonal indicates the diagonal size of source display in inch. The value shall be in the range of 0 to 1023, inclusive. If source_diagonal is not present, it shall be inferred to be 42 */			
			dv_metadata.dv_meta8_2[73] = (dv_diagonal >> 8) & 0xff;
			dv_metadata.dv_meta8_2[74]	= dv_diagonal & 0xff;	

			/* DV Mapping mode (Perceptual = 0,Absolute(Verify) = 1, Relative(Calibrate) = 2, Unknown=3, None = 256, // 0x00000100) */
			dv_metadata.dv_meta8_2[92] = dv_metadata_map_mode & 0xff;
			
			/* Level 1 ext metadata block -- Current Scene minPQ, maxPQ, avgPQ(in 12-bit PQ encoding) */
			/* The value shall be in the range of 0 to 4095, inclusive. If min_PQ is not present, it shall be inferred to be equal to the value of source_min_PQ */
			dv_metadata.dv_meta8_2[81] = (dv_minpq  >> 8) & 0xff;
			dv_metadata.dv_meta8_2[82] = dv_minpq & 0xff;
			/* The value shall be in the range of 0 to 4095, inclusive. If max_PQ is not present, it shall be inferred to be equal to the value of source_max_PQ */
			dv_metadata.dv_meta8_2[83] = (dv_maxpq >> 8) & 0xff;
			dv_metadata.dv_meta8_2[84] = dv_maxpq & 0xff;
			/* The value shall be in the range of 0 to 4095, inclusive. If avg_PQ is not present, it shall be inferred to be equal to the value of (source_min_PQ + source_max_PQ)/2 */
			dv_metadata.dv_meta8_2[85] = (((dv_minpq + dv_maxpq)/2) >> 8) & 0xff;
			dv_metadata.dv_meta8_2[86] = ((dv_minpq + dv_maxpq)/2) & 0xff;
	
			crc = ofApp::crc32mpeg(dv_metadata.dv_meta8_2,124);
 
			dv_metadata.dv_meta8_2[124] = crc>>24;
			dv_metadata.dv_meta8_2[125] = (crc>>16)&0xff;
			dv_metadata.dv_meta8_2[126] = (crc>>8)&0xff;
			dv_metadata.dv_meta8_2[127] =crc&0xff;
			dv_meta_update = 0;
		}	
	}								 
	dv_metadata.dv_map_mode = dv_map_mode;
	dv_metadata.dv_minpq = dv_minpq;
	dv_metadata.dv_maxpq = dv_maxpq;
	dv_metadata.dv_diagonal = dv_diagonal;
	dv_metadata.dv_color_space = dv_color_space;

}

/*
 ##########################################################
 #                   Create DoVi Metadata                 #
 ##########################################################
*/
void ofApp::dovi_metadata_create() {
	int Y=0, Cb=0, Cr=0;
	int num_bits=0;
	ofShortPixels short_pix;
	ofPixels pix;
	ofShortImage short_img;
	ofImage img;


	if (ofxRPI4Window::bit_depth == 10) {
		short_pix.allocate(ofGetWindowWidth(), 2, OF_IMAGE_COLOR_ALPHA);
		short_pix.setColor(1023);
	} else {
		pix.allocate(ofGetWindowWidth(), 2, OF_IMAGE_COLOR_ALPHA);
		pix.setColor(255);
	}


	ofApp::dovi_metadata_update();
	unsigned char mask = 1; // Bit mask
	unsigned char bits[8];
	unsigned char total_bits[1024] = {0};
	int i, j = CHAR_BIT-1;

	int n = sizeof(dv_metadata_active)/sizeof(dv_metadata_active[0]);

	if (ofxRPI4Window::dv_profile == 1) memcpy(dv_metadata_active, dv_metadata.dv_meta8_1, sizeof(dv_metadata_active)); //DoVi Profile 8.1
	if (ofxRPI4Window::dv_profile == 2) memcpy(dv_metadata_active, dv_metadata.dv_meta8_2, sizeof(dv_metadata_active)); //DoVi Profile 8.2


	// Extract the bits
	for (int k=0; k < n; k++) {
//		printf("byte 0x%02x : ",dv_metadata[k]);
		for ( i = 0; i < 8; i++,j--,mask = 1) {
			// Mask each bit in the byte and store it
			bits[i] =(dv_metadata_active[k] & (mask<<=j))  !=0;

//			printf("%d", bits[i]);
			total_bits[num_bits] = bits[i];
			num_bits++;
		}

		//		puts("");
		j = CHAR_BIT-1;

	}
	//    printf("Total number of Cal bits %d\n",num_bits);

	/* Create DoVi RPU Display Management Data */
	int x=0;
	int cycles=0;

	for(auto line: pix.getLines(0,2)) {

		for(auto pixel: line.getPixels()) {
			if (cycles < 3) {
				if (x == 1024) {
					x = 0;
					cycles++;
				}				
		//		printf("posx=%d posy=%d z=%d Before: Y %d ,Cb %d , Cr %d ",x, y, z, Y, Cb, Cr);
				if (ofxRPI4Window::bit_depth == 10){
					Cr = 1016;
					Cb = 0xff80; 
				} else {
					Y = 128;// << shift;
					Cb = dv_meta_black;// << shift;
				}
				if (total_bits[x] == 0) {
					if (ofxRPI4Window::bit_depth == 10) {
						Y = 0x1000;
//				Cb= 0;
					} else {
						Cr = 0;
					}
//				printf(".");
				}
				if (total_bits[x] == 1) {
					if (ofxRPI4Window::bit_depth == 10) {
						Y = 0x1010;
//				Cb = 1016;
					} else {
						Cr = 16;// << shift;
					}
//				printf("^");								
				}

				pixel[0] = Y;
				pixel[1] = Cb;
				pixel[2] = Cr;
	//			printf("==> After: Y %d ,Cb %d , Cr %d \n",Y, Cb, Cr);
			 	x++;	
			}
 			if (cycles == 3) break;
		}
	}

	if (ofxRPI4Window::bit_depth == 10) {

		short_img.setFromPixels(short_pix);
		ofSet10bitColor(1023,1023,1023,1023); 
		fbo_dovi.begin();
		short_img.getTexture().setTextureMinMagFilter(GL_NEAREST, GL_NEAREST);
		// The metadata is 3 x 1024 pixels plus one. A 1920 wide frame carries it on
		// row 0 and the start of row 1. A wider frame holds all of it on row 0, and
		// the rest of both rows was never written, so drawing it put a full white
		// line at the top of the picture (the right end of row 0, the start of row 1).
		int dv_meta_row0 = ofGetWindowWidth() < 3073 ? ofGetWindowWidth() : 3073;
		short_img.drawSubsection(0,0,dv_meta_row0,1,0,0,dv_meta_row0,1);
		if (ofGetWindowWidth() < 3073) short_img.drawSubsection(0,1,1153,1,0,1);
		fbo_dovi.end();
	} else {
		img.setFromPixels(pix);
		ofSetColor(255,255,255,255); 
		fbo_dovi.begin();
		img.getTexture().setTextureMinMagFilter(GL_NEAREST, GL_NEAREST);
		// The metadata is 3 x 1024 pixels plus one. A 1920 wide frame carries it on
		// row 0 and the start of row 1. A wider frame holds all of it on row 0, and
		// the rest of both rows was never written, so drawing it put a full white
		// line at the top of the picture (the right end of row 0, the start of row 1).
		int dv_meta_row0 = ofGetWindowWidth() < 3073 ? ofGetWindowWidth() : 3073;
		img.drawSubsection(0,0,dv_meta_row0,1,0,0,dv_meta_row0,1);
		if (ofGetWindowWidth() < 3073) img.drawSubsection(0,1,1153,1,0,1);
		fbo_dovi.end();	
	}	
}	
	
/*
 ##########################################################
 #                   Draw DoVi Pattern/Image              #
 ##########################################################
*/
void ofApp::dovi_metadata_mux() {

	ofApp::dovi_metadata_match_black();

	if (ofxRPI4Window::bit_depth == 10) {
		ofSetColor(1023,1023,1023,1023); 
		fbo10.draw(0,0,ofGetWindowWidth(),ofGetWindowHeight());
		fbo_dovi.draw(0,0,ofGetWindowWidth(),2);		
	} else {
		ofSetColor(255,255,255,255); 
		fbo8.draw(0,0,ofGetWindowWidth(),ofGetWindowHeight());		
		fbo_dovi.draw(0,0,ofGetWindowWidth(),2);
		}
}



/*
 * The metadata pixels carry their data in one chroma bit and are otherwise
 * black, code 256. A full-range calibration patch has a code 0 surround, and
 * the TVs that ask for full range show code 256 as a dim grey, so the metadata
 * showed as a line at the top of the picture. There the metadata uses code 16,
 * about 0.01 cd/m2 at a 2500 cd/m2 peak. Never code 0: a 2022 C2 then shows no
 * picture at all (measured; 16 is the lowest code tried that it accepts).
 * BG=-1 keeps the frame, and with it the black already in use.
 */
void ofApp::dovi_metadata_match_black() {
	if (ofxRPI4Window::bit_depth != 8 || arr_redbg[i][to_draw] == -1) return;
	const int black=(arr_redbg[i][to_draw] == 0 && arr_greenbg[i][to_draw] == 0 && arr_bluebg[i][to_draw] == 0) ? 1 : 16;
	if (black == dv_meta_black) return;
	dv_meta_black=black;
	ofApp::dovi_metadata_create();
}

/*
 ##########################################################
 #                   Set DoVi Background                  #
 ##########################################################
*/
void ofApp::setDoViBackground(int redbg, int greenbg, int bluebg) {
	ofApp::setColor(redbg,greenbg,bluebg);
	ofApp::shader_begin(0);

	ofDrawRectangle(0,0,ofGetWindowWidth(),ofGetWindowHeight());

	ofApp::shader_end(0);
}

/*
 * Standard DV draws into fbo8, which nothing clears between frames. Solid
 * patterns repaint it with setDoViBackground (pattern shader), but an IMAGE
 * pattern runs the image shader instead (colorspace_on=0), so setBackground
 * painted nothing and a moving image (the idle screensaver hopping every
 * 20 s) left every earlier copy behind. A neutral BG packs to the same tunnel
 * bytes on even and odd pixels (Cb = Cr = 2048), so a plain clear to
 * (Cb>>4, Y>>4, (Y&15)|((Cb&15)<<4)) is exact: tunnel black 256 is
 * (128,16,0). A coloured BG keeps the old behaviour. BG=-1 keeps the frame.
 */
void ofApp::dovi_image_background() {
	if (ofxRPI4Window::shader_init || ofxRPI4Window::bit_depth != 8) return;
	if (arr_redbg[i][to_draw] == -1) return;
	const int r=arr_redbg[i][to_draw], g=arr_greenbg[i][to_draw], b=arr_bluebg[i][to_draw];
	if (r != g || g != b) return;
	int smax=arr_source_max[i][to_draw];
	int y=static_cast<int>(ofClamp(r,0,4095));
	if (smax == 1023) y=static_cast<int>(ofClamp(r,0,1023)) << 2;
	else if (smax != 4095) y=static_cast<int>(ofClamp(r,0,255)) << 4;
	const int c=2048;
	fbo8.begin();
	ofClear(static_cast<float>(c >> 4), static_cast<float>(y >> 4),
	        static_cast<float>((y & 15) | ((c & 15) << 4)), 255.0f);
	fbo8.end();
}

/*
 ##########################################################
 #                        FBO Allocate                    #
 ##########################################################
*/
void ofApp::fbo_allocate() {
	if (ofxRPI4Window::is_std_DoVi) {
		ofFboSettings settings;
        settings.width                      = ofGetWidth();
        settings.height                     = 2;
        settings.internalformat             = GL_RGBA;
		//set pixel precision
        settings.minFilter                  = GL_NEAREST;
        settings.maxFilter                  = GL_NEAREST;

		//allocate dovi metadata fbo, uses 8bit texture
//		fbo_dovi.allocate(ofGetWindowWidth(),2, GL_RGBA);
		fbo_dovi.allocate(settings);
		fbo_dovi.begin();
		ofClear(0,0,0,0);
		fbo_dovi.end();

		if (ofxRPI4Window::bit_depth == 10) {
			//allocate 10bit fbo
			settings.height 					= ofGetWindowHeight();
			settings.internalformat             = GL_RGB10_A2;
			//fbo10.allocate(ofGetWindowWidth(),ofGetWindowHeight(), GL_RGB10_A2);
			fbo10.allocate(settings);
			fbo10.begin();
			ofClear10bit(0,0,0,0);
			fbo10.end();
		} else {
			//allocate 8bit fbo
			settings.height = ofGetWindowHeight();
			fbo8.allocate(settings);
	//		fbo8.allocate(ofGetWindowWidth(),ofGetWindowHeight(), GL_RGBA);
			fbo8.begin();
			ofClear(0,0,0,0);
			fbo8.end();
		}
	}
}

/*
 ##########################################################
 #                       DoVi CRC32                       #
 ##########################################################
*/
unsigned int ofApp::crc32mpeg(unsigned char *message, size_t l)
{
   size_t i, j;
   unsigned int crc, msb;

   crc = 0xFFFFFFFF;
   for(i = 0; i < l; i++) {
      // xor next byte to upper bits of crc
      crc ^= (((unsigned int)message[i])<<24);
      for (j = 0; j < 8; j++) {    // Do eight times.
            msb = crc>>31;
            crc <<= 1;
            crc ^= (0 - msb) & 0x04C11DB7;
      }

   }
#if 0   
   printf("crc %x ", crc>>24);
   printf("crc %x ", (crc>>16)&0xff);
   printf("crc %x ", (crc>>8)&0xff);
   printf("crc %x\n", crc&0xff);
#endif 

  return crc;         // don't complement crc on output
}


/*
 ##########################################################
 #                        Old Routines                    #
 ##########################################################
*/



#if 0
/*
 ##########################################################
 #                   Inject DoVi Metadata                 #
 ##########################################################
*/
void ofApp::dovi_metadata_inject(int bit_depth) {
	int Y=0, Cb=0, Cr=0;
	int width=0, height=0, channels=0;
	int num_bits=0;
	unsigned short *short_pixels;
	unsigned char *pixels;
	//	ofFbo fbo_dovi;
	ofShortPixels short_pix;
	ofPixels pix;
	ofShortImage short_img;
	ofImage img;

	if (bit_depth == 10) {
		short_pix.allocate(ofGetWindowWidth(), 2, OF_IMAGE_COLOR_ALPHA);
		short_pix.setColor(1023);
	} else {

		pix.allocate(ofGetWindowWidth(), 2, OF_IMAGE_COLOR_ALPHA);
		pix.setColor(255);
	}


	ofApp::dovi_metadata_update();
	unsigned char mask = 1; // Bit mask
	unsigned char bits[8];
	unsigned char total_bits[1024] = {0};
	int i, j = CHAR_BIT-1;


		
	int n = sizeof(dv_metadata_active)/sizeof(dv_metadata_active[0]);

	if (ofxRPI4Window::dv_profile == 1) memcpy(dv_metadata_active, dv_metadata.dv_meta8_1, sizeof(dv_metadata_active));
	if (ofxRPI4Window::dv_profile == 2) memcpy(dv_metadata_active, dv_metadata.dv_meta8_2, sizeof(dv_metadata_active));

	// Extract the bits
	for (int k=0; k < n; k++) {
//		printf("byte 0x%02x : ",dv_metadata[k]);
		for ( i = 0; i < 8; i++,j--,mask = 1) {
		// Mask each bit in the byte and store it
			bits[i] =(dv_metadata_active[k] & (mask<<=j))  !=0;
//			printf("%d", bits[i]);
			total_bits[num_bits] = bits[i];
			num_bits++;
		}

	//		puts("");
		j = CHAR_BIT-1;

	}
	//    printf("Total number of Cal bits %d\n",num_bits);

	/* Create DoVi RPU Display Management Data */
	int x=0;
	int cycles=0;
	int shift = bit_depth - 8;
	int index;

	for(auto line: pix.getLines(0,2)){

		for(auto pixel: line.getPixels()){
			if (cycles < 3) {
				if (x == 1024) {
					x = 0;
					cycles++;
				}				
		//		printf("posx=%d posy=%d z=%d Before: Y %d ,Cb %d , Cr %d ",x, y, z, Y, Cb, Cr);
				if (bit_depth == 10){
					Cr = 1016;
					Cb = 0xff80; 
				} else {
					Y = 128;// << shift;
					Cb = 16;// << shift;
				}
				if (total_bits[x] == 0) {
					if (bit_depth == 10) {
						Y = 0x1000;
//				Cb= 0;
					} else {
						Cr = 0;
					}
//				printf(".");
				}
				if (total_bits[x] == 1) {
					if (bit_depth == 10) {
						Y = 0x1010;
//				Cb = 1016;
					} else {
						Cr = 16;// << shift;
					}
//				printf("^");								
				}

				pixel[0] = Y;
				pixel[1] = Cb;
				pixel[2] = Cr;
	//			printf("==> After: Y %d ,Cb %d , Cr %d \n",Y, Cb, Cr);
			 	x++;	
			 }
 			if (cycles == 3) break;
			}
	}

	if (bit_depth == 10) {
		ofSet10bitColor(1023,1023,1023,1023); 
		short_img.setFromPixels(short_pix);
		fbo_dovi.begin();
		short_img.getTexture().setTextureMinMagFilter(GL_NEAREST, GL_NEAREST);
		// The metadata is 3 x 1024 pixels plus one. A 1920 wide frame carries it on
		// row 0 and the start of row 1. A wider frame holds all of it on row 0, and
		// the rest of both rows was never written, so drawing it put a full white
		// line at the top of the picture (the right end of row 0, the start of row 1).
		int dv_meta_row0 = ofGetWindowWidth() < 3073 ? ofGetWindowWidth() : 3073;
		short_img.drawSubsection(0,0,dv_meta_row0,1,0,0,dv_meta_row0,1);
		if (ofGetWindowWidth() < 3073) short_img.drawSubsection(0,1,1153,1,0,1);
		fbo_dovi.end();
		fbo10.draw(0,0,ofGetWindowWidth(),ofGetWindowHeight());
		fbo_dovi.draw(0,0,ofGetWindowWidth(),2);		
	} else {
			
		ofSetColor(255,255,255,255); 
		img.setFromPixels(pix);
		fbo_dovi.begin();
		img.getTexture().setTextureMinMagFilter(GL_NEAREST, GL_NEAREST);
		// The metadata is 3 x 1024 pixels plus one. A 1920 wide frame carries it on
		// row 0 and the start of row 1. A wider frame holds all of it on row 0, and
		// the rest of both rows was never written, so drawing it put a full white
		// line at the top of the picture (the right end of row 0, the start of row 1).
		int dv_meta_row0 = ofGetWindowWidth() < 3073 ? ofGetWindowWidth() : 3073;
		img.drawSubsection(0,0,dv_meta_row0,1,0,0,dv_meta_row0,1);
		if (ofGetWindowWidth() < 3073) img.drawSubsection(0,1,1153,1,0,1);
		fbo_dovi.end();
		fbo8.draw(0,0,ofGetWindowWidth(),ofGetWindowHeight());
		fbo_dovi.draw(0,0,ofGetWindowWidth(),2);
	}
}
#endif 
#if 0
void ofApp::dovi_dump() {
		int Y=0, Cb=0, Cr=0;
		//Getting pointer to pixel array of image
		unsigned char *pixels = img.getPixels().getData();
		//Calculate number of pixel components
		int width = img.getPixels().getWidth();
		int height = img.getPixels().getHeight();
		int channels = img.getPixels().getNumChannels();
		int num_bits=0;
		int hex_num=0;

		unsigned char mask = 1; // Bit mask
		unsigned char bits[8];
		unsigned char total_y0_bits[1920] = {0};
		unsigned char total_y1_bits[1920] = {0};
//		int i, j = CHAR_BIT-1;
//		int n = sizeof(byte)/sizeof(byte[0]);

		for (int y=0; y<height; y++) {
			num_bits=0;
			for (int x=0; x<width; x++) {
        
				//Read pixel (x,y) color components
				int index = channels * (x + width * y);
					num_bits++;
					Y = pixels[ index ];
					Cb = pixels[ index + 1 ];
					Cr = pixels[ index + 2 ];
					if (y==0) { 
						printf("posx=%d posy=%d  Before: Y %d ,Cb %d , Cr %d \n",x, y, Y, Cb, Cr);
						
						if (Cr == 16) {
						  total_y0_bits[x] = 1;
						} 
						if (Cr == 0) {
						  total_y0_bits[x] = 0;
						}

					}
					if (y==1) { 
						printf("posx=%d posy=%d  Before: Y %d ,Cb %d , Cr %d \n",x, y, Y, Cb, Cr);
						
						if (Cr == 16) {
						  total_y1_bits[x] = 1;
						} 
						if (Cr == 0) {
						  total_y1_bits[x] = 0;
						}

					}
					

			}	
		}
		printf("Y0 ");
		for ( int x=0; x < num_bits;x+=8) {
			for (int i=0; i < 8; i++) {
			   
				hex_num = (hex_num<<1)|total_y0_bits[i+x];
			   

			}
			printf("0x%02x, ", hex_num);
			hex_num=0;

		}
		puts("");
		printf("Y1 ");
		for ( int x=0; x < num_bits;x+=8) {
			for (int i=0;i < 8; i++) {
				hex_num = (hex_num<<1)|total_y1_bits[i+x];

			}
			printf("0x%02x, ", hex_num);
			hex_num=0;


		}
		puts("");

}
#endif 
#if 0
void ofApp::dovi_rpu_inject() {
	if (ofxRPI4Window::avi_info.rgb_quant_range == 1 && ofxRPI4Window::avi_info.output_format == 2) {
		int Y=0, Cb=0, Cr=0;
		//Getting pointer to pixel array of image
		unsigned char *pixels = img.getPixels().getData();
		//Calculate number of pixel components
		int width = img.getPixels().getWidth();
		int height = img.getPixels().getHeight();
		int channels = img.getPixels().getNumChannels();
		int num_bits=0;
		unsigned char byte[] = {0x00,0x00,0x00,0x01,0x19,0x08,0x09,0x00,0x40,0x61,0xb6,0x50,0x6f,0x00,0x3f,0xf8,0x01,0xff,
								0xc0,0x0f,0xff,0xd0,0x00,0x00,0x10,0x00,0x00,0x1b,0x00,0x00,0x03,0x02,0x00,0x00,0x03,0x03,
								0x60,0x00,0x00,0x40,0x00,0x00,0x68,0x80,0x00,0x0c,0x7c,0x1a,0x44,0x80,0x03,0xf1,0x6c,0x11,
								0x0c,0x80,0x00,0x04,0x2f,0xa9,0x5c,0x00,0x00,0x03,0x00,0x00,0x20,0x00,0x00,0x03,0x00,0x20,
								0x00,0x00,0x03,0x01,0x0a,0xe7,0xfa,0x8f,0xfa,0x8f,0xfa,0x8d,0x0a,0xe7,0xfa,0x8f,0xfa,0x8f,
								0xfa,0x8d,0x0a,0xe7,0xff,0xfc,0x00,0x00,0x03,0x00,0x00,0x03,0x00,0x00,0x03,0x00,0x01,0x90,
								0x81,0xf7,0x38,0x05,0x45,0x30,0x08,0x01,0x3c,0x80,0x8c,0x00,0xc0,0x28,0x21,0x22,0x98,0x00,
								0x80,0x08,0x00,0x80,0x01,0x00,0x02,0x02,0x00,0x00,0x03,0x00,0x09,0x06,0x0f,0xa0,0x00,0x32,
								0x00,0x00,0x03,0x00,0x00,0x46,0xf1,0x99,0x5c,0x80 };

		unsigned char mask = 1; // Bit mask
		unsigned char bits[8];
		unsigned char total_bits[1500] = {0};
		int i, j = CHAR_BIT-1;
		int n = sizeof(byte)/sizeof(byte[0]);

		// Extract the bits
		for (int k=0; k < n; k++) {
			printf("byte 0x%02x : ",byte[k]);
			for ( i = 0; i < 8; i++,j--,mask = 1) {
			// Mask each bit in the byte and store it
				bits[i] =( byte[k] & (mask<<=j))  !=0;

				printf("%d", bits[i]);
				total_bits[num_bits] = bits[i];
				num_bits++;
			}

			puts("");
			j = CHAR_BIT-1;

		}
		printf("Total number of bits %d\n",num_bits);
		int z=0;
		for (int y=0; y<height; y++) {
			for (int x=0; x<width; x++) {
        
				//Read pixel (x,y) color components
				int index = channels * (x + width * y);
				
					Y = pixels[ index ];
					Cb = pixels[ index + 1 ];
					Cr = pixels[ index + 2 ];

					if (index == 0) { //set metadata identifier to 0b00, single packet contains all DM metadata
					//	printf("z=%d Before: Y %d ,Cb %d , Cr %d ",z, Y, Cb, Cr);

						Cb &= 0x3fe;
						Cr &= 0x3fe;
						printf("..");
					}
					if ((z <= num_bits) && (index >= 0)) {
					//	printf("z=%d Before: Y %d ,Cb %d , Cr %d ",z, Y, Cb, Cr);

						if (z % 2 == 0) {
							//printf(" even ");
							if (total_bits[z] == 0) {
								Cb &= 0x3fe;
							//	Cb = 
								printf(".");
							} else {
								Cb |= 1;
								printf("^");
							}
						}else{
							//printf(" odd ");
							if (total_bits[z] == 0) {
								Cr &= 0x3fe;
								printf(".");
							} else {
								Cr |= 1;
								printf("^");
							}
						}
		//		printf("==> After: Y %d ,Cb %d , Cr %d \n",Y, Cb, Cr);
						z++;
						
					pixels[ index + 1 ] = Cb;
					pixels[ index + 2 ] = Cr;
					}

			}
		}
puts("");
	}

	//Calling img.update() to apply changes
	img.update();

}


#endif
